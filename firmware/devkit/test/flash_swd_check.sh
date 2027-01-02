#!/usr/bin/env bash
# flash_r2c_mcuboot_swd.sh against stand-ins for the three tools: what it reads, when it refuses, that a refusal never
# writes. No probe, no board.  bash test/flash_swd_check.sh [merged.hex]   (without a real build a small made-up one)
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
# the chip: its words in files named by address; every call in $T/log
cat >"$T/bin/fake" <<'F'
#!/usr/bin/env bash
t=$(basename "$0"); echo "$t $*" >>"$FAKE/log"
w() { cat "$FAKE/$(tr A-F a-f <<<"${1#0x}")"; }
back() { while IFS= read -r l; do [ "${l:7:2}" != 00 ] || printf %s "${l:9:64}"; done <"$1" | xxd -r -p >"$2"; }
while [ $# -gt 0 ]; do
  case "$t $1" in
  "pyocd read32 "*) a=${1#read32 }; echo "${a#0x}:  $(w "$a")    |....|" ;;
  "pyocd load "*) grep -v "^:00000001FF$" "${1#load }" >>"$FAKE/written" ;;
  "pyocd savemem "*) back "$FAKE/written" "${1##* }"; [ -z "${BAD:-}" ] || printf x | dd of="${1##* }" conv=notrunc 2>/dev/null ;;
  "nrfjprog --memrd") echo "0x${2#0x}: $(w "$2")    |....|" ;;
  "nrfjprog --program") cp "$2" "$FAKE/written" ;;
  "probe-rs b32") w "$2" ;;
  "probe-rs hex") cp "${!#}" "$FAKE/written" ;;
  esac; shift
done
F
chmod +x "$T/bin/fake"; for t in pyocd nrfjprog probe-rs; do ln -s fake "$T/bin/$t"; done
export FAKE=$T PATH="$T/bin:$PATH"
chip() { echo "$1" >"$T/10000100"; echo "$2" >"$T/10000104"; echo "$3" >"$T/10001208"; echo 89abcdef >"$T/10000060"; echo 01234567 >"$T/10000064"; rm -f "$T/written" "$T/log"; }
ID=0123456789ABCDEF
HEX=${1:-}
if [ -z "$HEX" ]; then
  HEX=$T/merged.hex
  python3 - "$HEX" <<'P'
import struct, sys
sys.path.insert(0, ".")
from lr_smp import _fake_image
out = []
def put(at, data):
    for i in range(0, len(data), 16):
        d = data[i:i + 16]; b = bytes([len(d)]) + (at + i).to_bytes(2, "big") + b"\0" + d
        out.append(f":{b.hex().upper()}{-sum(b) & 255:02X}\n")
put(0, struct.pack("<II", 0x20004000, 0x201) + bytes(64)); put(0xC000, _fake_image(b"app" * 500))
open(sys.argv[1], "w").write("".join(out) + ":00000001FF\n")
P
fi
S="bash ./flash_r2c_mcuboot_swd.sh"
refuses() { local want=$1; shift; if out=$("$@" 2>&1); then echo "passed: $*"; exit 1; fi; grep -q -- "$want" <<<"$out" || { echo "$*: $out"; exit 1; }; [ ! -e "$T/written" ] || { echo "WROTE: $*"; exit 1; }; }

for t in pyocd nrfjprog probe-rs; do
  export SWD_TOOL=$t
  chip 00052840 41414430 ffffffff  # AAD0
  out=$($S --check); grep -q "AAD0" <<<"$out"; grep -q "device ID  $ID" <<<"$out"; grep -q "stays so" <<<"$out"
  ! grep -qE -- 'load|halt|program|erase |reset|write|recover|memwr' "$T/log" || { echo "$t: --check did more than read"; cat "$T/log"; exit 1; }
  refuses "this board is $ID" $S --flash "$HEX" --id 0000000000000000
  chip 00052840 41414630 ffffffff; refuses "put UICR.APPROTECT right first" $S --flash "$HEX" --id $ID  # AAF0, would lock itself
  chip 00052840 41414430 ffffff00; refuses "put UICR.APPROTECT right first" $S --flash "$HEX" --id $ID
  chip 00052832 41414430 ffffffff; refuses "not an nRF52840" $S --flash "$HEX" --id $ID
  chip 00052840 41414630 0000005a; $S --flash "$HEX" --id $ID >/dev/null
  if [ "$t" = pyocd ]; then
    grep -q -- '-O cmsis_dap.limit_packets=true' "$T/log" || { echo "pyocd must limit CMSIS-DAP packets"; cat "$T/log"; exit 1; }
    grep -q -- '-O resume_on_disconnect=false .*-c write32 0x40010600 0x6e524635 -c load ' "$T/log" || { echo "pyocd load must stay halted and feed WDT"; cat "$T/log"; exit 1; }
    [ "$(grep -o -- '-c write32 0x40010600 0x6e524635' "$T/log" | wc -l)" -eq 17 ] || { echo "pyocd must feed WDT before each 64 KB slice and readback"; cat "$T/log"; exit 1; }
    grep -q -- '-O resume_on_disconnect=true -c reset$' "$T/log" || { echo "pyocd final reset must release debug mode"; cat "$T/log"; exit 1; }
    grep -q -- '-O resume_on_disconnect=true -c read32 ' "$T/log" || { echo "pyocd read32 must release debug mode"; cat "$T/log"; exit 1; }
  fi
  if [ "$t" = nrfjprog ]; then
    grep -q -- '--memwr 0x40010600 --val 0x6e524635' "$T/log" || { echo "nrfjprog must feed WDT before program"; cat "$T/log"; exit 1; }
  fi
  # all of the 1 MB, nothing of the UICR (one 04 record per 64 KB, none of them 0x1000)
  [ "$(grep -c '^:02000004' "$T/written")" = 16 ] && ! grep -q '^:020000041000' "$T/written" && [ "$(grep -c '^:20' "$T/written")" = 32768 ]
  ! grep -qE -- 'recover|mass|erase-all|chiperase|chip-erase|eraseall' "$T/log" || { echo "$t: mass erase"; exit 1; }
  : >"$T/10001208"; rm -f "$T/written"; refuses "Nothing was changed" $S --flash "$HEX" --id $ID  # one word not read
  : >"$T/10000100"; rm -f "$T/written"; refuses "Nothing was changed" $S --check  # locked, or no probe
done
export SWD_TOOL=pyocd
chip 00052840 41414430 ffffffff
head -3 "$HEX" >"$T/cut.hex"; refuses "cut short" $S --flash "$T/cut.hex" --id $ID
printf ':020000040008F2\n:0420000001020304D2\n:00000001FF\n' >"$T/high.hex"; refuses "not r2c-mcuboot" $S --flash "$T/high.hex" --id $ID
printf ':00000001FF\n' >"$T/empty.hex"; refuses "no MCUboot" $S --flash "$T/empty.hex" --id $ID
[ ! -e "$T/log" ]  # a bad file: the board was not even read
refuses "" $S --flash "$HEX"; refuses "" $S; refuses "" $S --erase
if BAD=1 $S --flash "$HEX" --id $ID >"$T/o" 2>&1 || ! grep -q "VERIFY FAILED" "$T/o"; then echo "a bad read-back passed"; exit 1; fi
echo "flash_swd_check ok"
