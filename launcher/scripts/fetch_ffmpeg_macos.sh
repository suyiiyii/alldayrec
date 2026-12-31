#!/bin/bash
# Fetch or stage a verified macOS ffmpeg binary into launcher/.build_assets/ffmpeg/bin/ffmpeg
# without committing large binaries into Git.
#
# Usage:
#   ./scripts/fetch_ffmpeg_macos.sh --url <zip-or-bin-url> --sha256 <64-hex> [--arch arm64|x86_64]
#   ./scripts/fetch_ffmpeg_macos.sh --from-local "$(command -v ffmpeg)" [--sha256 <64-hex>]
#
# Environment overrides:
#   FFMPEG_DOWNLOAD_URL   URL to a macOS ffmpeg zip archive or raw binary
#   FFMPEG_SHA256         Expected SHA-256 hex checksum of the downloaded artifact

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCHER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
STAGE_DIR="${LAUNCHER_DIR}/.build_assets/ffmpeg"
BIN_DIR="${STAGE_DIR}/bin"
OUT_BIN="${BIN_DIR}/ffmpeg"

DOWNLOAD_URL="${FFMPEG_DOWNLOAD_URL:-}"
EXPECTED_SHA256="${FFMPEG_SHA256:-}"
LOCAL_BIN=""
EXPECTED_ARCH=""

usage() {
  cat <<'EOF'
Usage:
  fetch_ffmpeg_macos.sh --url <url> --sha256 <sha256> [--arch arm64|x86_64]
  fetch_ffmpeg_macos.sh --from-local <path-to-ffmpeg> [--sha256 <sha256>] [--arch arm64|x86_64]

Stages a verified macOS ffmpeg executable into launcher/.build_assets/ffmpeg/bin/ffmpeg
and copies launcher/licenses/FFMPEG_LICENSE.txt alongside it.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --url)
      DOWNLOAD_URL="${2:-}"
      shift 2
      ;;
    --sha256)
      EXPECTED_SHA256="${2:-}"
      shift 2
      ;;
    --from-local)
      LOCAL_BIN="${2:-}"
      shift 2
      ;;
    --arch)
      EXPECTED_ARCH="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

verify_sha256() {
  local target_file="$1"
  local want="$2"
  local got
  got="$(shasum -a 256 "${target_file}" | awk '{print $1}')"
  if [ -n "${want}" ] && [ "${got}" != "${want}" ]; then
    echo "ERROR: SHA-256 mismatch for ${target_file}" >&2
    echo "  expected: ${want}" >&2
    echo "  actual:   ${got}" >&2
    exit 1
  fi
  echo "SHA-256 (${target_file}): ${got}"
}

mkdir -p "${BIN_DIR}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [ -n "${LOCAL_BIN}" ]; then
  if [ ! -x "${LOCAL_BIN}" ]; then
    echo "ERROR: local ffmpeg is not executable: ${LOCAL_BIN}" >&2
    exit 1
  fi
  verify_sha256 "${LOCAL_BIN}" "${EXPECTED_SHA256}"
  cp "${LOCAL_BIN}" "${OUT_BIN}"
elif [ -n "${DOWNLOAD_URL}" ]; then
  if [ -z "${EXPECTED_SHA256}" ]; then
    echo "ERROR: --sha256 (or FFMPEG_SHA256) is required when downloading from a URL" >&2
    exit 2
  fi
  ARCHIVE="${TMP_DIR}/ffmpeg-download"
  echo "Downloading ffmpeg from ${DOWNLOAD_URL}..."
  curl -fsSL --retry 3 --connect-timeout 15 -o "${ARCHIVE}" "${DOWNLOAD_URL}"
  verify_sha256 "${ARCHIVE}" "${EXPECTED_SHA256}"

  if file "${ARCHIVE}" | grep -qi 'Zip archive'; then
    unzip -q "${ARCHIVE}" -d "${TMP_DIR}/unpacked"
    FOUND_BIN="$(find "${TMP_DIR}/unpacked" -type f -name ffmpeg | head -n 1)"
    if [ -z "${FOUND_BIN}" ]; then
      echo "ERROR: zip archive did not contain an ffmpeg executable" >&2
      exit 1
    fi
    cp "${FOUND_BIN}" "${OUT_BIN}"
  elif file "${ARCHIVE}" | grep -qi 'gzip compressed\|tar archive\|xz compressed'; then
    mkdir -p "${TMP_DIR}/unpacked"
    tar -xf "${ARCHIVE}" -C "${TMP_DIR}/unpacked"
    FOUND_BIN="$(find "${TMP_DIR}/unpacked" -type f -name ffmpeg | head -n 1)"
    if [ -z "${FOUND_BIN}" ]; then
      echo "ERROR: archive did not contain an ffmpeg executable" >&2
      exit 1
    fi
    cp "${FOUND_BIN}" "${OUT_BIN}"
  else
    cp "${ARCHIVE}" "${OUT_BIN}"
  fi
else
  echo "ERROR: provide either --url <url> --sha256 <hash> or --from-local <path>" >&2
  usage >&2
  exit 2
fi

chmod 755 "${OUT_BIN}"

if [ -n "${EXPECTED_ARCH}" ]; then
  if ! lipo -archs "${OUT_BIN}" 2>/dev/null | grep -qw "${EXPECTED_ARCH}"; then
    echo "ERROR: staged ffmpeg does not contain required architecture '${EXPECTED_ARCH}' (found: $(lipo -archs "${OUT_BIN}" 2>/dev/null || file "${OUT_BIN}"))" >&2
    exit 1
  fi
fi

# Verify binary runs and capture version/license metadata alongside staged binary.
"${OUT_BIN}" -version | head -n 3 > "${STAGE_DIR}/FFMPEG_VERSION.txt"
cp "${LAUNCHER_DIR}/licenses/FFMPEG_LICENSE.txt" "${STAGE_DIR}/FFMPEG_LICENSE.txt"

echo "Staged ffmpeg -> ${OUT_BIN}"
cat "${STAGE_DIR}/FFMPEG_VERSION.txt"
