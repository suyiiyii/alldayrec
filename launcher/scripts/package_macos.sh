#!/bin/bash
# Build AllDayRec.app for macOS and bundle:
#   1. Standalone AllDayRec Python server runtime (`Contents/Resources/server/alldayrec`)
#   2. Verified statically linked ffmpeg binary (`Contents/Resources/bin/ffmpeg`)
#   3. Third-party license notices (`Contents/Resources/licenses/`)
#
# Usage:
#   ./scripts/package_macos.sh [--debug|--release] [--skip-ffmpeg] [--skip-server]
#
# Optional signing:
#   APPLE_SIGN_IDENTITY="Developer ID Application: ..."  (defaults to ad-hoc "-")
#   When a non-ad-hoc Developer ID identity is provided, hardened runtime and
#   secure timestamps (`--options runtime --timestamp`) are enabled automatically.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCHER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${LAUNCHER_DIR}/.." && pwd)"
BUILD_MODE="release"
SKIP_FFMPEG="0"
SKIP_SERVER="0"
PYTHON_VERSION="${ALLDAYREC_BUNDLE_PYTHON_VERSION:-3.12}"

while [ $# -gt 0 ]; do
  case "$1" in
    --debug)
      BUILD_MODE="debug"
      shift
      ;;
    --release)
      BUILD_MODE="release"
      shift
      ;;
    --skip-ffmpeg)
      SKIP_FFMPEG="1"
      shift
      ;;
    --skip-server)
      SKIP_SERVER="1"
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

verify_static_dylibs() {
  local target_bin="$1"
  local bad_libs
  bad_libs="$(otool -L "${target_bin}" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/)' || true)"
  if [ -n "${bad_libs}" ]; then
    echo "ERROR: ${target_bin} links non-system dynamic libraries:" >&2
    echo "${bad_libs}" >&2
    exit 1
  fi
}

bundle_server() {
  local resources_dir="$1"
  local server_src="${REPO_ROOT}/server"
  local server_dst="${resources_dir}/server"
  local py_cache="${LAUNCHER_DIR}/.build_assets/python-standalone"

  if [ ! -f "${server_src}/pyproject.toml" ]; then
    echo "ERROR: server/pyproject.toml not found at ${server_src}" >&2
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    echo "ERROR: uv is required to build the standalone server bundle into AllDayRec.app" >&2
    exit 1
  fi

  echo "==> Building standalone AllDayRec server runtime (Python ${PYTHON_VERSION})..."
  rm -rf "${server_dst}"
  mkdir -p "${server_dst}" "${py_cache}"

  # Fetch relocatable python-build-standalone managed by uv so a clean Mac needs no Python/uv.
  uv python install --managed-python --install-dir "${py_cache}" "${PYTHON_VERSION}"
  local py_home
  py_home="$(find "${py_cache}" -maxdepth 1 -mindepth 1 -type d -name "cpython-${PYTHON_VERSION}*" | head -n 1)"
  if [ -z "${py_home}" ] || [ ! -x "${py_home}/bin/python3" ]; then
    echo "ERROR: failed to locate standalone Python ${PYTHON_VERSION} under ${py_cache}" >&2
    exit 1
  fi

  cp -R "${py_home}" "${server_dst}/python"
  uv venv --relocatable --python "${server_dst}/python/bin/python3" "${server_dst}/venv"
  uv pip install --python "${server_dst}/venv/bin/python" --no-cache "${server_src}"

  # Relocatable launcher wrapper inside Contents/Resources/server/alldayrec
  cat > "${server_dst}/alldayrec" <<'WRAPPER'
#!/bin/sh
set -eu
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
export PYTHONHOME="${SCRIPT_DIR}/python"
export VIRTUAL_ENV="${SCRIPT_DIR}/venv"
export PATH="${SCRIPT_DIR}/../bin:${VIRTUAL_ENV}/bin:${PYTHONHOME}/bin:${PATH}"
exec "${VIRTUAL_ENV}/bin/python" -m alldayrec "$@"
WRAPPER
  chmod 755 "${server_dst}/alldayrec"

  echo "==> Verifying bundled server CLI..."
  "${server_dst}/alldayrec" --help >/dev/null
  echo "==> Bundled standalone server into ${server_dst}/alldayrec"
}

cd "${LAUNCHER_DIR}"

echo "==> Building Flutter macOS app (${BUILD_MODE})..."
flutter build macos "--${BUILD_MODE}"

if [ "${BUILD_MODE}" = "release" ]; then
  APP_PATH="${LAUNCHER_DIR}/build/macos/Build/Products/Release/AllDayRec.app"
else
  APP_PATH="${LAUNCHER_DIR}/build/macos/Build/Products/Debug/AllDayRec.app"
fi

if [ ! -d "${APP_PATH}" ]; then
  echo "ERROR: expected app bundle not found at ${APP_PATH}" >&2
  exit 1
fi

RESOURCES_DIR="${APP_PATH}/Contents/Resources"
mkdir -p "${RESOURCES_DIR}/licenses"
cp "${LAUNCHER_DIR}/THIRD_PARTY_NOTICES.md" "${RESOURCES_DIR}/licenses/THIRD_PARTY_NOTICES.md"
cp "${LAUNCHER_DIR}/licenses/FFMPEG_LICENSE.txt" "${RESOURCES_DIR}/licenses/FFMPEG_LICENSE.txt"

STAGED_FFMPEG="${LAUNCHER_DIR}/.build_assets/ffmpeg/bin/ffmpeg"
if [ "${SKIP_FFMPEG}" = "0" ]; then
  if [ ! -x "${STAGED_FFMPEG}" ]; then
    echo "ERROR: staged static ffmpeg not found at ${STAGED_FFMPEG}" >&2
    echo "Run ./scripts/fetch_ffmpeg_macos.sh first, or pass --skip-ffmpeg for UI-only dev builds." >&2
    exit 1
  fi
  verify_static_dylibs "${STAGED_FFMPEG}"
  mkdir -p "${RESOURCES_DIR}/bin"
  cp "${STAGED_FFMPEG}" "${RESOURCES_DIR}/bin/ffmpeg"
  chmod 755 "${RESOURCES_DIR}/bin/ffmpeg"
  if [ -f "${LAUNCHER_DIR}/.build_assets/ffmpeg/FFMPEG_VERSION.txt" ]; then
    cp "${LAUNCHER_DIR}/.build_assets/ffmpeg/FFMPEG_VERSION.txt" "${RESOURCES_DIR}/licenses/FFMPEG_VERSION.txt"
  fi
  echo "==> Bundled static ffmpeg into ${RESOURCES_DIR}/bin/ffmpeg"
  "${RESOURCES_DIR}/bin/ffmpeg" -version | head -n 1
fi

if [ "${SKIP_SERVER}" = "0" ]; then
  bundle_server "${RESOURCES_DIR}"
fi

SIGN_ID="${APPLE_SIGN_IDENTITY:--}"
SIGN_ARGS=(--force --sign "${SIGN_ID}")
if [ "${SIGN_ID}" != "-" ]; then
  SIGN_ARGS+=(--options runtime --timestamp)
fi

echo "==> Signing bundle with identity: ${SIGN_ID}"
if [ -x "${RESOURCES_DIR}/bin/ffmpeg" ]; then
  codesign "${SIGN_ARGS[@]}" "${RESOURCES_DIR}/bin/ffmpeg"
fi
if [ -d "${RESOURCES_DIR}/server" ]; then
  find "${RESOURCES_DIR}/server" -type f \( -name '*.so' -o -name '*.dylib' -o -perm -111 \) | while IFS= read -r bin_file; do
    if file "${bin_file}" | grep -q 'Mach-O'; then
      codesign "${SIGN_ARGS[@]}" "${bin_file}"
    fi
  done
fi
codesign "${SIGN_ARGS[@]}" --deep "${APP_PATH}"
codesign --verify --deep --strict "${APP_PATH}"

echo "==> Packaged successfully: ${APP_PATH}"
