#!/bin/bash
# Build the custom AllDayRec R2C 1.2 UF2 / BLE OTA bootloader (Adafruit_nRF52_Bootloader 0.10.0, S140 6.1.1).
# Uses the NCS v2.7.0 arm-zephyr-eabi-gcc toolchain when NCS/LR_NCS_INSTALL_DIR is set, or arm-none-eabi-gcc.
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
SRC="${R2C_BL_SRC:-/tmp/r2c-bootloader}"
VER="0.10.0"

if [ ! -d "$SRC/.git" ]; then
  git clone --depth 1 --branch "$VER" https://github.com/adafruit/Adafruit_nRF52_Bootloader.git "$SRC"
  git -C "$SRC" submodule update --init --depth 1
fi

# Reset tracked upstream files before applying our recovery patch so repeated builds stay idempotent.
git -C "$SRC" checkout -- .
if [ -f "$D/bootloader.patch" ]; then
  git -C "$SRC" apply --ignore-whitespace "$D/bootloader.patch"
fi

mkdir -p "$SRC/src/boards/alldayrec_r2c" "$D/build"
cp -f "$D/board/board.mk" "$D/board/board.h" "$D/board/pinconfig.c" "$SRC/src/boards/alldayrec_r2c/"

cd "$SRC"
TARGET="_build/build-alldayrec_r2c/alldayrec_r2c_bootloader-${VER}_s140_6.1.1.hex"
if [ -n "${LR_NCS_INSTALL_DIR:-}" ]; then
  nrfutil sdk-manager toolchain launch --ncs-version v2.7.0 --install-dir "$LR_NCS_INSTALL_DIR" -- \
    make -j"${LR_BUILD_JOBS:-8}" BOARD=alldayrec_r2c GIT_VERSION="$VER" CROSS_COMPILE=arm-zephyr-eabi- PYTHON=python3 "$TARGET"
else
  make -j"${LR_BUILD_JOBS:-8}" BOARD=alldayrec_r2c GIT_VERSION="$VER" CROSS_COMPILE="${CROSS_COMPILE:-arm-none-eabi-}" PYTHON="${PYTHON:-python3}" "$TARGET"
fi

cp -f "$TARGET" "$D/build/"
cp -f "_build/build-alldayrec_r2c/alldayrec_r2c_bootloader-${VER}.hex" "$D/build/"
ls -lh "$D/build/"
