#!/usr/bin/env python3
"""Generate Adafruit nRF52 Bootloader (SDK11) settings HEX (at 0x000FF000) for an app HEX
starting at 0x00026000 (S140 6.1.1), plus optional R2C 1.2 UICR HEX (NFCPINS=GPIO, REGOUT0 untouched).

Usage:
  uv run --with intelhex python firmware/bootloader-r2c/gen_settings.py \
      --app firmware/devkit/build/lr-r2c/zephyr/zephyr.hex \
      --out firmware/bootloader-r2c/build/r2c_settings.hex \
      --uicr-out firmware/bootloader-r2c/build/r2c_uicr.hex
"""
import argparse
import struct
from intelhex import IntelHex

APP_START = 0x00026000
SETTINGS_ADDR = 0x000FF000
BANK_VALID_APP = 0x0001


def crc16_compute(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc = ((crc >> 8) & 0xFF) | ((crc << 8) & 0xFF00)
        crc ^= b
        crc ^= (crc & 0xFF) >> 4
        crc ^= ((crc << 8) << 4) & 0xFFFF
        crc ^= (((crc & 0xFF) << 4) << 1) & 0xFFFF
    return crc & 0xFFFF


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True, help="Application Intel HEX (start 0x26000)")
    ap.add_argument("--out", required=True, help="Output settings Intel HEX (0xFF000)")
    ap.add_argument("--uicr-out", help="Optional output R2C 1.2 UICR Intel HEX (NFCPINS=0xFFFFFFFE)")
    ap.add_argument("--fxx", action="store_true", help="Include APPROTECT=0x5A for nRF52840 build code F+")
    args = ap.parse_args()

    ih = IntelHex(args.app)
    min_addr, max_addr = ih.minaddr(), ih.maxaddr()
    if min_addr != APP_START:
        raise SystemExit(f"Unexpected app start 0x{min_addr:08X} (expected 0x{APP_START:08X})")
    size = max_addr - APP_START + 1
    # Align size to 4 bytes (padding gaps with 0xFF as erased flash)
    if size & 3:
        size = (size + 3) & ~3
    img = bytes(ih.tobinarray(start=APP_START, size=size, pad=0xFF))
    crc = crc16_compute(img)

    # bootloader_settings_t (ARM EABI 4-byte aligned uint32_t after three uint16_t -> 2B pad):
    #   uint16_t bank_0;       // 0x0001 BANK_VALID_APP
    #   uint16_t bank_0_crc;   // crc16_compute(app_addr, bank_0_size)
    #   uint16_t bank_1;       // 0x0000 BANK_INVALID_APP
    #   uint16_t _pad;         // 0x0000
    #   uint32_t bank_0_size;  // image byte length
    #   uint32_t sd_image_size, bl_image_size, app_image_size, sd_image_start; // 0
    settings = struct.pack("<HHHHIIIII", BANK_VALID_APP, crc, 0, 0, size, 0, 0, 0, 0)
    out = IntelHex()
    out.frombytes(settings, offset=SETTINGS_ADDR)
    out.write_hex_file(args.out)
    print(f"Generated {args.out}: app=0x{APP_START:06X} size={size} B crc16=0x{crc:04X}")

    if args.uicr_out:
        uicr = IntelHex()
        # NFCPINS = 0xFFFFFFFE (P0.09/P0.10 GPIO); PSELRESET & REGOUT0 intentionally left erased (0xFFFFFFFF)
        # because R2C 1.2 has no reset button on P0.18 and runs in Normal Voltage mode (VDDH=VDD=3.0V).
        uicr.frombytes(struct.pack("<I", 0xFFFFFFFE), offset=0x1000120C)
        if args.fxx:
            uicr.frombytes(struct.pack("<I", 0x0000005A), offset=0x10001208)
        uicr.write_hex_file(args.uicr_out)
        print(f"Generated {args.uicr_out} (NFCPINS=0xFFFFFFFE, fxx={args.fxx})")


if __name__ == "__main__":
    main()
