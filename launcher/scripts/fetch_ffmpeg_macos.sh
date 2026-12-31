#!/bin/bash
# Fetch or stage a verified, statically linked macOS ffmpeg binary into
# launcher/.build_assets/ffmpeg/bin/ffmpeg without committing large binaries into Git.
#
# Usage:
#   ./scripts/fetch_ffmpeg_macos.sh --url <static-zip-or-bin-url> --sha256 <64-hex> [--arch arm64|x86_64]
#   ./scripts/fetch_ffmpeg_macos.sh --from-local <path-to-static-ffmpeg> [--sha256 <64-hex>] [--arch arm64|x86_64]
#
# Hard gate:
#   Rejects any ffmpeg binary that dynamically links non-system libraries
#   (e.g. Homebrew Cellar dylibs) via `otool -L` so the packaged `.app` works on a
#   clean Mac with no Homebrew installed.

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
  fetch_ffmpeg_macos.sh --url <static-url> --sha256 <64-hex> [--arch arm64|x86_64]
  fetch_ffmpeg_macos.sh --from-local <path-to-static-ffmpeg> [--sha256 <64-hex>] [--arch arm64|x86_64]

Stages a verified, self-contained macOS ffmpeg executable into
launcher/.build_assets/ffmpeg/bin/ffmpeg and verifies via `otool -L` that it links
only Apple system libraries (/System/Library/* and /usr/lib/*).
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

verify_static_dylibs() {
  local target_bin="$1"
  if ! command -v otool >/dev/null 2>&1; then
    echo "ERROR: otool is required on macOS to verify ffmpeg dynamic library dependencies" >&2
    exit 1
  fi
  local bad_libs
  bad_libs="$(otool -L "${target_bin}" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/)' || true)"
  if [ -n "${bad_libs}" ]; then
    echo "ERROR: ffmpeg links non-system dynamic libraries and will fail on a clean Mac:" >&2
    echo "${bad_libs}" >&2
    echo "Provide a standalone static macOS ffmpeg build (do NOT use Homebrew's dynamically linked ffmpeg)." >&2
    exit 1
  fi
  echo "otool -L check passed: only Apple system libraries linked."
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
  if [ -z "${EXPECTED_SHA256}" ] || ! echo "${EXPECTED_SHA256}" | grep -Eq '^[0-9a-fA-F]{64}$'; then
    echo "ERROR: a 64-hex --sha256 (or FFMPEG_SHA256) is required when downloading from a URL" >&2
    exit 2
  fi
  ARCHIVE="${TMP_DIR}/ffmpeg-download"
  echo "Downloading static ffmpeg from ${DOWNLOAD_URL}..."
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
  echo "ERROR: provide either --url <static-url> --sha256 <64-hex> or --from-local <path-to-static-ffmpeg>" >&2
  usage >&2
  exit 2
fi

chmod 755 "${OUT_BIN}"

if [ -n "${EXPECTED_ARCH}" ]; then
  if ! lipo -archs "${OUT_BIN}" 2>/dev/null | grep -qw "${EXPECTED_ARCH}"; then
    echo "ERROR: staged ffmpeg does not contain required architecture '${EXPECTED_ARCH}' (found: $(lipo -archs "${OUT_BIN}" 2>/dev/null || file "${OUT_BIN}"))" >&2
    rm -f "${OUT_BIN}"
    exit 1
  fi
fi

# Hard reject non-system dynamic libraries (e.g. Homebrew Cellar dylibs).
if ! verify_static_dylibs "${OUT_BIN}"; then
  rm -f "${OUT_BIN}"
  exit 1
fi

# Verify binary runs and capture version/license metadata alongside staged binary.
"${OUT_BIN}" -version | head -n 4 > "${STAGE_DIR}/FFMPEG_VERSION.txt"
cp "${LAUNCHER_DIR}/licenses/FFMPEG_LICENSE.txt" "${STAGE_DIR}/FFMPEG_LICENSE.txt"

echo "Staged static ffmpeg -> ${OUT_BIN}"
cat "${STAGE_DIR}/FFMPEG_VERSION.txt"
