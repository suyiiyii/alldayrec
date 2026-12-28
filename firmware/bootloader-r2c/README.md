# AllDayRec R2C 1.2 Custom UF2 / BLE OTA Bootloader

Custom board definition for [Adafruit_nRF52_Bootloader](https://github.com/adafruit/Adafruit_nRF52_Bootloader) `0.10.0` (SoftDevice S140 `6.1.1`, app at `0x26000`), tailored specifically for **R2C 1.2** (`nRF52840-QIAA-R`).

## Why Stock `nice!nano` Bootloader MUST NOT Be Used on R2C 1.2

1. **Buzzer safety (`P0.15`)**: Stock `nice!nano` PWMs `P0.15` as its status LED; on R2C 1.2 `P0.15` drives `Q2` -> `BZ1` buzzer! Here `LED_PRIMARY_PIN = P1.15` (D1 Green), `LED_SECONDARY_PIN = P1.13` (D1 Red), and `board_init2()` explicitly clamps `P0.15` **OUTPUT LOW**.
2. **Comparator safety (`P0.17`)**: `P0.17` (`MIC_DAT`) is driven push-pull by `U5` (`MCP6561`). `board_init2()` explicitly configures `P0.17` as **INPUT NOPULL**.
3. **Normal Voltage mode (`3.0 V`)**: R2C 1.2 ties `VDDH = VDD = 3.0 V` via `U3` (`SGM2036-3.0`). `UICR_REGOUT0_VALUE` is intentionally omitted so the bootloader never writes `REGOUT0 = 3.3 V`.
4. **No 32.768 kHz crystal (`X1`)**: Uses internal `LFRC` (`NRF_CLOCK_LF_SRC_RC`).
5. **No `BUTTON_DFU` on `SW1` (`P0.31`)**: Keeps `SW1` System OFF wakeup from falsely triggering DFU; enter DFU via BLE OTA (`GPREGRET=0xA8`/`0xB1`), USB 1200 bps touch (`GPREGRET=0x57`), or SWD.
6. **Sealed / USB-less OTA recovery (`DEFAULT_TO_OTA_DFU = 1` + `bootloader.patch`)**:
   - `board/board.h` and `board/board.mk` enable `DEFAULT_TO_OTA_DFU = 1` so any invalid/erased app, watchdog reset, or 6-minute DFU timeout always boots back into BLE OTA (`AdaDFU`) instead of USB-only DFU.
   - `bootloader.patch` fixes `dfu_single_bank.c` and `dfu_transport_ble.c` so validation failure (`CRC_ERROR` on `CP 0x04`) unlocks the DFU state machine back to `DFU_STATE_IDLE` (clearing stale received byte counts), `dfu_reset()` (`CP 0x06`) sets `restart_into_bootloader` whenever a DFU session was in progress or Bank 0 has no valid app, and pstorage wait loops keep feeding the hardware watchdog while preserving `CP 0x07` mid-transfer resume.

## Build & Flash

```bash
# Build merged MBR + S140 6.1.1 + bootloader HEX (requires NCS v2.7.0 toolchain or arm-none-eabi-gcc)
bash firmware/bootloader-r2c/build.sh

# Generate valid bootloader settings (0xFF000) and R2C UICR (NFCPINS=0xFFFFFFFE)
uv run --with intelhex python firmware/bootloader-r2c/gen_settings.py \
  --app firmware/devkit/build/lr-r2c/zephyr/zephyr.hex \
  --out firmware/bootloader-r2c/build/r2c_settings.hex \
  --uicr-out firmware/bootloader-r2c/build/r2c_uicr.hex
```
