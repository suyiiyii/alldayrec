"""lr.sh build r2c-mcuboot's last step: what in the built files would harm the board or break an update, read from the
build itself (both images' .config and ELF, the partitions), not from the options asked for.
    python3 lr_mcuboot_check.py build/lr-r2c-mcuboot
"""
import re
import struct
import sys
from pathlib import Path

# the board's rules, for the app and for MCUboot alike: Normal Voltage 3.0 V, no 32.768 kHz crystal, SWD as the UICR says
BOARD = {"SOC_DCDC_NRF52X": "y", "SOC_DCDC_NRF52X_HV": None, "CLOCK_CONTROL_NRF_K32SRC_RC": "y",
         "CLOCK_CONTROL_NRF_K32SRC_XTAL": None, "CLOCK_CONTROL_NRF_K32SRC_500PPM": "y",
         "CLOCK_CONTROL_NRF_K32SRC_RC_CALIBRATION": "y", "NRF_APPROTECT_USE_UICR": "y", "NRF_APPROTECT_LOCK": None}
APP = {**BOARD, "BOOTLOADER_MCUBOOT": "y", "MCUMGR_TRANSPORT_BT": "y", "MCUMGR_TRANSPORT_BT_AUTHEN": None, "WATCHDOG": "y"}
# fed while it swaps, two slots, and no driver that could move a pin (P0.15 the buzzer, P0.17 the mic's output)
BOOT = {**BOARD, "BOOT_SWAP_USING_MOVE": "y", "BOOT_VALIDATE_SLOT0": "y", "BOOT_SIGNATURE_TYPE_ECDSA_P256": "y",
        "BOOT_WATCHDOG_FEED": "y", "NRFX_WDT0": "y", "FPROTECT": "y",
        **dict.fromkeys(("GPIO", "REGULATOR", "SERIAL", "CONSOLE", "USB_DEVICE_STACK", "PWM"))}


def unfit(dotconfig: str, want: dict) -> list:
    got = dict(re.findall(r"^CONFIG_(\w+)=(.*)$", dotconfig, re.M))
    return [f"CONFIG_{k}={got.get(k, 'n')} (wants {w or 'n'})" for k, w in want.items() if got.get(k) != w]


def symbols(path: Path) -> dict:
    """{name: address} of a 32-bit little-endian ELF"""
    d = path.read_bytes()
    off, size, n = struct.unpack_from("<I", d, 32)[0], *struct.unpack_from("<HH", d, 46)
    sh = [struct.unpack_from("<10I", d, off + i * size) for i in range(n)]
    out = {}
    for s in sh:
        if s[1] == 2:  # SHT_SYMTAB
            names = sh[s[6]][4]
            for i in range(s[4], s[4] + s[5], 16):
                name, value = struct.unpack_from("<II", d, i)
                out[d[names + name:d.index(b"\0", names + name)].decode()] = value
    return out


def main(build: Path) -> int:
    app, boot = build / "zephyr", build / "mcuboot/zephyr"
    bad = ["app: " + p for p in unfit((app / ".config").read_text(), APP)]
    bad += ["MCUboot: " + p for p in unfit((boot / ".config").read_text(), BOOT)]
    # what a crash left in the app's __noinit RAM (lr_log.c's records, lr_store.c's audio) is there for the next boot only if
    # MCUboot, which runs between, keeps to the RAM below it
    boot_end, noinit = symbols(boot / "zephyr.elf")["_end"], symbols(app / "zephyr.elf")["__bss_end"]
    if boot_end > noinit:
        bad.append(f"MCUboot uses RAM to 0x{boot_end:x}, over the app's __noinit from 0x{noinit:x}")
    if bad:
        print("NOT FOR A BOARD:\n  " + "\n  ".join(bad), file=sys.stderr)
        return 1
    size, room = (boot / "zephyr.bin").stat().st_size, 0xC000
    img, slot = (app / "app_update.bin").stat().st_size, 0x76000
    print(f"MCUboot {size} of {room} B, RAM to 0x{boot_end:x} (the app's __noinit from 0x{noinit:x}); "
          f"app_update.bin {img} of a {slot} B slot")
    return 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1])))
