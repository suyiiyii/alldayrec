#!/usr/bin/env bash
# The first flash of lr.sh build r2c-mcuboot (MCUboot + app), over SWD; later updates go over Bluetooth (lr_smp.py ota).
#   ./flash_r2c_mcuboot_swd.sh --check                            reads only, the board keeps running: chip, device ID, lock
#   ./flash_r2c_mcuboot_swd.sh --flash merged.hex --id DEVICEID   --check's device ID: this board and no other
# --flash ERASES THE WHOLE INTERNAL FLASH: the old firmware and its bootloader, the pairings, settings and event log. The
# recordings (the SPI NOR) and the UICR stay. It then reads everything back and restarts the board.
# The tool: pyocd, nrfjprog or probe-rs, the first one installed; SWD_TOOL=... takes another, SWD_PROBE=... one of several
# probes. A locked chip is never unlocked here (that erases all of it): see what --check says.
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd -P)"
usage() { sed -n '3,4s/^# *//p' "$0" >&2; exit 2; }

MODE=${1:-} HEX='' ID=''
case "$MODE" in
--check) [ $# = 1 ] || usage ;;
--flash) [ $# = 4 ] && [ "$3" = --id ] || usage; HEX=$2 ID=$4 ;;
*) usage ;;
esac

TOOL=${SWD_TOOL:-}
if [ -z "$TOOL" ]; then
  for t in pyocd nrfjprog probe-rs; do if command -v $t >/dev/null; then TOOL=$t; break; fi; done
fi
P=${SWD_PROBE:-}
case "$TOOL" in
pyocd)    run() { pyocd commander -W ${P:+-u "$P"} -t nrf52840 --no-config -O chip_erase=sector \
                    -O auto_unlock=false -O cmsis_dap.limit_packets=true "$@" </dev/null; } ;;
nrfjprog) run() { nrfjprog -f NRF52 ${P:+-s "$P"} "$@" </dev/null; } ;;
probe-rs) run() { local c=$1; shift; probe-rs "$c" --non-interactive --chip nRF52840_xxAA ${P:+--probe "$P"} "$@" </dev/null; } ;;
*) echo "needs pyocd (uv tool install pyocd), nrfjprog or probe-rs" >&2; exit 2 ;;
esac

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

word() {  # one 32-bit word, 8 hex digits; none: what the tool said
  case $TOOL in
  pyocd)    run --connect attach -O resume_on_disconnect=true -c "read32 $1" ;;
  nrfjprog) run --memrd "$1" --n 4 ;;
  probe-rs) run read b32 "$1" 1 ;;
  esac >"$T/out" 2>&1 || true
  # "10000100:  00052840 |..|", "0x10000100: 00052840 |..|", "00052840"
  local w; w=$(tr a-f A-F <"$T/out" | sed -nE 's/^((0X|0x)?'"${1#0x}"': +)?([0-9A-F]{8})( .*)?$/\3/p' | head -1)
  [ -n "$w" ] || { tail -5 "$T/out" >&2; echo "0x${1#0x} not read: no probe, no power, or the chip is locked (APPROTECT). Nothing was changed.
A locked chip opens only by a mass erase of everything, UICR too: pyocd erase --mass, nrfjprog --recover or probe-rs erase
--allow-erase-all, by hand and only when nothing on it is needed." >&2; return 1; }
  echo "$w"
}

check() {
  local part var
  # each || return: "check || rc=" below turns set -e off in here
  part=$(word 0x10000100) || return 1; var=$(word 0x10000104) || return 1; LOCK=$(word 0x10001208) || return 1
  DEVID=$(word 0x10000064) || return 1; DEVID+=$(word 0x10000060) || return 1
  CODE=$(printf "\\x${var:0:2}\\x${var:2:2}\\x${var:4:2}\\x${var:6:2}")
  echo "chip       nRF${part:3} $CODE, by $TOOL"
  echo "device ID  $DEVID"
  [ "$part" = 00052840 ] || { echo "not an nRF52840: not for this board" >&2; return 1; }
  # build code F and later: SWD is closed after every reset unless the UICR and the firmware both say open
  case "$CODE" in
  ??[F-Z]*) case "$LOCK" in
         ??????5A) echo "SWD        open, and stays so (UICR.APPROTECT 0x$LOCK)" ;;
         *) echo "SWD        open now, UICR.APPROTECT 0x$LOCK: this build code locks itself at the next reset" ; return 3 ;;
         esac ;;
  *) case "$LOCK" in
         ??????00) echo "SWD        open now, UICR.APPROTECT 0x$LOCK: locks at the next reset" ; return 3 ;;
         *) echo "SWD        open, and stays so (UICR.APPROTECT 0x$LOCK, as it should be before build code F)" ;;
         esac ;;
  esac
}

if [ "$MODE" = --check ]; then
  check
  echo "to flash:  $0 --flash merged.hex --id $DEVID"
  exit
fi

# the file first, no board needed: MCUboot at 0, a good signed image at 0xC000, nothing above its slot. Filled up with 0xFF
# to the whole 1 MB, so what the old firmware left (its bootloader and settings lie where the new settings go) is erased
python3 - "$D" "$HEX" "$T/full" <<'P'
import struct, sys
sys.path.insert(0, sys.argv[1])
from lr_smp import image_info
flash, top, end = bytearray(b"\xff" * 0x100000), 0, False
for line in open(sys.argv[2]):
    r = bytes.fromhex(line.strip().lstrip(":"))
    if not r:
        continue
    if sum(r) & 255 or len(r) != r[0] + 5:
        sys.exit("the HEX file is damaged")
    at, kind, data = top + int.from_bytes(r[1:3], "big"), r[3], r[4:-1]
    if kind == 0:
        if at + len(data) > 0x82000:
            sys.exit(f"data at 0x{at:x}: not r2c-mcuboot's merged.hex")
        flash[at:at + len(data)] = data
    elif kind in (2, 4):
        top = int.from_bytes(data, "big") << (4 if kind == 2 else 16)
    end = kind == 1
if not end:
    sys.exit("the HEX file is cut short")
sp, pc = struct.unpack_from("<II", flash)
if not (0x20000000 < sp <= 0x20040000 and pc & 1 and pc < 0xC000):
    sys.exit("no MCUboot at 0: not merged.hex")
hdr, prot, size = struct.unpack_from("<HHI", flash, 0xC008)
tlvs = 0xC000 + hdr + size + prot
if tlvs > 0x82000 - 4:
    sys.exit("no image at 0xC000: not merged.hex")
try:
    info = image_info(bytes(flash[0xC000:tlvs + struct.unpack_from("<H", flash, tlvs + 2)[0]]))
except ValueError as e:
    sys.exit(f"the image at 0xC000: {e}")
print(f"merged.hex MCUboot + image {info['version']}, hash {info['hash'].hex()[:16]}")
open(sys.argv[3] + ".bin", "wb").write(flash)
def write_hex(path, start, stop):
    with open(path, "w") as f:
        def rec(at, kind, data):
            b = bytes([len(data)]) + at.to_bytes(2, "big") + bytes([kind]) + data
            f.write(f":{b.hex().upper()}{-sum(b) & 255:02X}\n")
        for at in range(start, stop, 32):
            if at % 0x10000 == 0 or at == start:
                rec(0, 4, (at >> 16).to_bytes(2, "big"))
            rec(at & 0xFFFF, 0, flash[at:at + 32])
        rec(0, 1, b"")
write_hex(sys.argv[3] + ".hex", 0, len(flash))
for i in range(16):
    write_hex(f"{sys.argv[3]}.{i}.hex", i * 0x10000, (i + 1) * 0x10000)
P

rc=0; check || rc=$?
# shortcut: the UICR is never written here; write 0x5A (build code F on) by the tool's own means when a board needs it
[ $rc != 3 ] || { echo "not flashed: put UICR.APPROTECT right first (0x0000005A from build code F on, erased before), or SWD is lost" >&2; exit 1; }
[ $rc = 0 ] || exit 1
[ "$(tr a-f A-F <<<"$ID")" = "$DEVID" ] || { echo "not flashed: this board is $DEVID, not $ID" >&2; exit 1; }

echo "erasing and writing 1 MB, ~1 min: leave the wires alone"
# a reset and halt first: a running MCUboot has write-protected itself until the next reset.
# SYSRESETREQ does not stop an already-running nRF52840 WDT (30 s on r2c), and the CPU runs while a flash algorithm
# programs; reload WDT.RR[0] (harmless when WDT is off) before programming and between 64 KB pyocd slices.
WDT_RR0=0x40010600 WDT_RELOAD=0x6e524635
case $TOOL in
pyocd)    cmds=(-c "reset halt")
          for i in $(seq 0 15); do
            cmds+=(-c "write32 $WDT_RR0 $WDT_RELOAD" -c "load $T/full.$i.hex")
          done
          cmds+=(-c "write32 $WDT_RR0 $WDT_RELOAD" -c "savemem 0 0x100000 $T/back.bin")
          run --connect halt -O resume_on_disconnect=false "${cmds[@]}"
          cmp "$T/full.bin" "$T/back.bin" || { echo "VERIFY FAILED: flash again before the board is used" >&2; exit 1; }
          run --connect attach -O resume_on_disconnect=true -c reset ;;
nrfjprog) run --halt; run --memwr $WDT_RR0 --val $WDT_RELOAD; run --program "$T/full.hex" --sectorerase --verify; run --reset ;;
probe-rs) run download --binary-format hex --verify --disable-progressbars "$T/full.hex"; run reset ;;
esac
echo "done, read back and the same. Take the probe off (pyocd releases debug mode on disconnect; with nrfjprog/probe-rs, power-cycle once if debug mode stays on), then:
  uv run --no-project --with bleak python lr_smp.py state --name LR-R2C-XXXX"
