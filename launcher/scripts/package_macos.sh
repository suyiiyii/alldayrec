#!/bin/bash
# Build AllDayRec.app for macOS and bundle staged ffmpeg + third-party licenses.
#
# Usage:
#   ./scripts/package_macos.sh [--debug|--release] [--skip-ffmpeg]
#
# Optional signing:
#   APPLE_SIGN_IDENTITY="Developer ID Application: ..."  (defaults to ad-hoc "-")

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCHER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_MODE="release"
SKIP_FFMPEG="0"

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
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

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
    echo "ERROR: staged ffmpeg not found at ${STAGED_FFMPEG}" >&2
    echo "Run ./scripts/fetch_ffmpeg_macos.sh first, or pass --skip-ffmpeg for dev builds." >&2
    exit 1
  fi
  mkdir -p "${RESOURCES_DIR}/bin"
  cp "${STAGED_FFMPEG}" "${RESOURCES_DIR}/bin/ffmpeg"
  chmod 755 "${RESOURCES_DIR}/bin/ffmpeg"
  if [ -f "${LAUNCHER_DIR}/.build_assets/ffmpeg/FFMPEG_VERSION.txt" ]; then
    cp "${LAUNCHER_DIR}/.build_assets/ffmpeg/FFMPEG_VERSION.txt" "${RESOURCES_DIR}/licenses/FFMPEG_VERSION.txt"
  fi
  echo "==> Bundled ffmpeg into ${RESOURCES_DIR}/bin/ffmpeg"
  "${RESOURCES_DIR}/bin/ffmpeg" -version | head -n 1
fi

SIGN_ID="${APPLE_SIGN_IDENTITY:--}"
echo "==> Signing bundle with identity: ${SIGN_ID}"
if [ -x "${RESOURCES_DIR}/bin/ffmpeg" ]; then
  codesign --force --sign "${SIGN_ID}" "${RESOURCES_DIR}/bin/ffmpeg"
fi
codesign --force --deep --sign "${SIGN_ID}" "${APP_PATH}"
codesign --verify --deep --strict "${APP_PATH}"

echo "==> Packaged successfully: ${APP_PATH}"
