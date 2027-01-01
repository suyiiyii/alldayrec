#!/bin/bash
# live-record builds of the devkit firmware, all from the command line (NCS v2.7.0 via nrfutil sdk-manager):
#   ./lr.sh build [sdmod|expansion]   sdmod: SPI SD module on the right header row (overlay/lr_sdmod.overlay); expansion: Seeed
#                                     Expansion Board Base for XIAO, SD CS on D2 (tests only)
#   ./lr.sh build promicro            ProMicro nRF52840 (nice!nano clone) + external PDM mic and SD module
#   ./lr.sh build promicro-p2         the same board as LR-P2: the spare ProMicro kept for tests (bootloader 0.10.0)
#   ./lr.sh build promicro-p3         the same board as LR-P3: the ProMicro wired into the boxed recorder
#   ./lr.sh build n4                  LR-N4: our own board, a bare nRF52840 with LR-P3's parts plus a second mic and an IMU
#   ./lr.sh build n5                  LR-N5: LR-N4 with a bare SPI NAND in place of the SD card (CONFIG_LR_NAND)
#   ./lr.sh build n5s                 LR-N5-S (R1): LR-N5 with its own balls (overlay/lr_n5s.overlay), a buzzer, DCDC off,
#                                     its side key (long press record / stop); flashed over SWD only, not by flash or pkg below
#   ./lr.sh build r2c                 LR-R2C (R2C 1.2): Normal-voltage 3.0 V board, LFRC (no X1), 8 MB SPI NOR (CONFIG_LR_NOR),
#                                     U5 comparator PDM mic on P0.13/P0.17, D1 LEDs P1.13/P1.15, SW1 P0.31, BZ1 P0.15
#   ./lr.sh build r2c-mcuboot         the same board with MCUboot's two slots in place of the Adafruit bootloader: first flash
#                                     over SWD (flash_r2c_mcuboot_swd.sh), then updates over SMP (lr_smp.py), undone by
#                                     themselves when the new image does not run; see README.md, LR-R2C 双分区
#   ./lr.sh build promicro-nand       LR-PN: a ProMicro with a W25N NAND on the SD module's pins, for tests
#   ./lr.sh flash [sdmod|expansion|promicro|promicro-p2|promicro-p3|n4|n5|promicro-nand]   a running firmware is sent to the UF2 bootloader by a 1200 bps touch
#   ./lr.sh pkg [sdmod|promicro|promicro-p2|promicro-p3|n4|n5|promicro-nand]    the build as a DFU package (build/lr-V/lr-V.zip) for lr_dfu.py; lr_release.py
#                                     builds, packs and uploads it to the server, where the app finds it
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
V=${2:-sdmod}
C=xiao_ble_sense_devkitv2-adafruit
OVL="$D/overlay/$C.overlay;$D/overlay/lr_sd.overlay"
# no speaker, no haptics; no Omi button: its code drives D4 and listens on D5, the I2C pins we keep free
EXTRA=(-DCONFIG_OMI_ENABLE_SPEAKER=n -DCONFIG_OMI_ENABLE_HAPTIC=n -DCONFIG_OMI_ENABLE_BUTTON=n)
case $V in
  sdmod) OVL="$OVL;$D/overlay/lr_sdmod.overlay" ;;
  expansion) OVL="$OVL;$D/overlay/xiao_expansion_base.overlay" ;;
  promicro|promicro-p2|promicro-p3|n4|n5|n5s|promicro-nand)
            M=LR-P1; [ "$V" = promicro ] || M=LR-P${V#promicro-p}  # LR-P2/P3: the same board, their own model and name
            [ "$V" != promicro-nand ] || M=LR-PN
            OVL="$OVL;$D/overlay/lr_promicro.overlay"
            N5=; [ "$V" != n5 ] && [ "$V" != n5s ] || N5=1  # LR-N5-S is LR-N5 with lr_n5s.overlay on top
            if [ "$V" = n4 ] || [ -n "$N5" ]; then  # LR-N4: the ProMicro's bootloader and pins, with its own changes on top
              M=LR-N${V#n} HW="LR-N${V#n} nRF52840" OVL="$OVL;$D/overlay/lr_n4.overlay"
              [ "$V" != n5s ] || M=LR-N5S HW="LR-N5S nRF52840"
              [ -z "$N5" ] || OVL="$OVL;$D/overlay/lr_n5.overlay"  # its card LDO enable and CHRG swapped balls
              # battery on AIN0, CHRG from chrg-gpios (P0.29 on N4, P0.31 on N5); Fxx chips ship locked: the UICR's
              # APPROTECT 0x5A (written at the first flash) only opens SWD if the app writes APPROTECT.DISABLE at
              # every boot, which SystemInit does with this
              # (the NCS 2.7 default, spelled out); never NRF_APPROTECT_LOCK. Its 32.768 kHz crystal X1 (Seiko SC-16S
              # Q-SC16S0322070AAAN, delivery spec WF11077297 [3]): ±20 ppm at 25 °C, -0.036 ppm/°C² ±10% about a 25 ±5 °C
              # turnover (-194 ppm at -40 °C, -167 at +85: its -40..+85 range), ±3 ppm a year, ±10 after two reflows
              # ([4] 7): ~240 ppm at the cold end after 5 years, ~70 over 0..45 °C. MPSL reads this at build time only
              EXTRA+=(-DCONFIG_LR_BATTERY_AIN0=y -DCONFIG_NRF_APPROTECT_USE_UICR=y -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_250PPM=y)
              # LR-N4 as the two boards were built (11-12 lab): no L1, so REG0 and REG1 both on their LDOs (with DCDC on
              # it hung on 11-11), the switch open = on, its mics +8 dB. Every LR-N4 package is this build (lr_release.py checks)
              [ "$V" != n4 ] || EXTRA+=(-DCONFIG_BOARD_ENABLE_DCDC=n -DCONFIG_BOARD_ENABLE_DCDC_HV=n
                                        -DCONFIG_LR_SWITCH_OPEN_ON=y -DCONFIG_LR_MIC_GAIN=0x38)
              # LR-N5-S's first boards on the LDOs too, till REG0 and REG1 on DCDC are each checked (FW-TODO-R31 FW-1
              # step 7); its buzzer driver, silent till a first article sets its duty cap (CONFIG_LR_BUZZER_DUTY_MAX)
              [ "$V" != n5s ] || EXTRA+=(-DCONFIG_BOARD_ENABLE_DCDC=n -DCONFIG_BOARD_ENABLE_DCDC_HV=n -DCONFIG_LR_BUZZER=y)
            else  # battery on VDDH, P0.13/P0.17 are not charger pins here; the clones' 32.768 kHz crystals run +47..+125 ppm
              HW="ProMicro nRF52840"
              EXTRA+=(-DCONFIG_LR_BATTERY_VDDH=y -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_250PPM=y)
            fi
            EXTRA+=("-DCONFIG_LR_NAME_PREFIX=\"$M\"" "-DCONFIG_BT_DEVICE_NAME=\"$M\"" "-DCONFIG_BT_DIS_MODEL=\"$M\""
                    "-DCONFIG_BT_DIS_HW_REV_STR=\"$HW\""
                    -DCONFIG_LR_ONE_LED=y)  # only led2's LED is fitted (P0.15; R1: P1.15; LR-N4: the yellow-green one): short flash codes
            # only LR-P3 and LR-N4 have the switch on P1.15, and keep a power trail while the battery cuts out
            # and phone mode (the card idle while the phone acks what it has: lr_store.c). Phone mode's way back to the
            # card mounts it, from a DFU write (BT RX) and the switch, low battery or 1200 bps touch (the system
            # workqueue) too: 1.9-2.2 KB at the most (-fcallgraph-info) plus an FPU frame, past their 2200 and 2048
            [ "$V" != promicro-p3 ] && [ "$V" != n4 ] || EXTRA+=(-DCONFIG_LR_SWITCH=y -DCONFIG_LR_POWER_TRACE=y -DCONFIG_LR_STORE_PHONE=y
                                               -DCONFIG_BT_RX_STACK_SIZE=2816 -DCONFIG_SYSTEM_WORKQUEUE_STACK_SIZE=2560)
            # LR-N5's switch and power trail; no phone mode (the NAND idles at 1-50 uA, no card to spare). The NAND
            # in place of the card (docs/nand-store.md 8): no FAT; SPIM3 wants errata 198's workaround
            [ -z "${N5:-}" ] || EXTRA+=(-DCONFIG_LR_POWER_TRACE=y
                                      -DCONFIG_BT_RX_STACK_SIZE=2816 -DCONFIG_SYSTEM_WORKQUEUE_STACK_SIZE=2560)
            [ "$V" != n5 ] || EXTRA+=(-DCONFIG_LR_SWITCH=y)
            # LR-N5-S's SW1 is a momentary key, not a slide switch: long press record / stop, short press wake (lr_switch.c)
            [ "$V" != n5s ] || EXTRA+=(-DCONFIG_LR_SWITCH=y -DCONFIG_LR_SWITCH_KEY=y)
            if [ -n "${N5:-}" ] || [ "$V" = promicro-nand ]; then
              OVL="$OVL;$D/overlay/lr_nand.overlay"
              [ "$V" != n5s ] || OVL="$OVL;$D/overlay/lr_n5s.overlay"  # last: its balls over N5's
              EXTRA+=(-DCONFIG_LR_NAND=y -DCONFIG_DISK_ACCESS=n -DCONFIG_FAT_FILESYSTEM_ELM=n
                      -DCONFIG_FS_FATFS_MOUNT_MKFS=n -DCONFIG_FS_FATFS_EXFAT=n -DCONFIG_NRF52_ANOMALY_198_WORKAROUND=y)
            fi ;;
  r2c|r2c-mcuboot)
            M=LR-R2C HW="LR-R2C nRF52840"
            OVL="$OVL;$D/overlay/lr_promicro.overlay;$D/overlay/lr_nand.overlay;$D/overlay/lr_r2c.overlay"
            # R2C 1.2: Normal Voltage mode (VDDH=VDD=3.0V -> REG1 DCDC on, REG0 HV DCDC off), LFRC (no X1 crystal),
            # 8 MB SPI NOR (GD25Q64ESIG on SPIM3), AIN0 battery divider, BQ21040 /CHG on P0.06, SW1 key on P0.31,
            # BZ1 buzzer on P0.15 (silent: DUTY_MAX=0 until acoustic test), no IMU/I2C/I2S, no FAT.
            EXTRA+=(-DCONFIG_LR_NOR=y -DCONFIG_LR_TENANT_AUTH=y -DCONFIG_NRF_OBERON=y -DCONFIG_BT_SMP_MIN_ENC_KEY_SIZE=16 -DCONFIG_LR_BATTERY_AIN0=y -DCONFIG_NRF_APPROTECT_USE_UICR=y
                    -DCONFIG_LR_STORE_PHONE=y -DCONFIG_LR_STORE_CARD_OFF=n
                    -DCONFIG_LR_OPUS_BITRATE=20000 -DCONFIG_LR_OPUS_COMPLEXITY=0 -DCONFIG_LR_OFFLINE_VAD=y
                    -DCONFIG_LR_ONLINE_VAD=y -DCONFIG_LR_BLE_LONG_INTERVAL=y
                    -DCONFIG_LR_BLE_BONDED_ADV_MIN=1200 -DCONFIG_LR_BLE_BONDED_ADV_MAX=1600
                    -DCONFIG_BT_CTLR_TX_PWR_ANTENNA=4 -DCONFIG_BT_ID_MAX=2
                    -DCONFIG_LR_CARD_EVERY_MS=30000 -DCONFIG_LR_BATTERY_REFRESH_MS=60000
                    -DCONFIG_LR_POWER_REUSE_ADC=y -DCONFIG_LR_POWER_TRACE_BATCH=y -DCONFIG_LR_MAIN_LOOP_BATT_MS=1000
                    -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_RC=y -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_XTAL=n
                    -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_500PPM=y -DCONFIG_CLOCK_CONTROL_NRF_K32SRC_RC_CALIBRATION=y
                    -DCONFIG_BOARD_ENABLE_DCDC=y -DCONFIG_BOARD_ENABLE_DCDC_HV=n
                    -DCONFIG_LR_BUZZER=y -DCONFIG_LR_BUZZER_DUTY_MAX=200
                    -DCONFIG_LR_MIC_GAIN=0x38
                    -DCONFIG_LR_SWITCH=y -DCONFIG_LR_SWITCH_KEY=y
                    -DCONFIG_LR_ONE_LED=y -DCONFIG_LR_CHARGE_LED_CUE=y -DCONFIG_LR_POWER_TRACE=y
                    -DCONFIG_BT_RX_STACK_SIZE=2816 -DCONFIG_SYSTEM_WORKQUEUE_STACK_SIZE=2560
                    "-DCONFIG_LR_NAME_PREFIX=\"$M\"" "-DCONFIG_BT_DEVICE_NAME=\"$M\"" "-DCONFIG_BT_DIS_MODEL=\"$M\""
                    "-DCONFIG_BT_DIS_HW_REV_STR=\"$HW\""
                    -DCONFIG_LSM6DSL=n -DCONFIG_SENSOR=n -DCONFIG_I2C=n -DCONFIG_I2S=n
                    -DCONFIG_DISK_ACCESS=n -DCONFIG_FAT_FILESYSTEM_ELM=n
                    -DCONFIG_FS_FATFS_MOUNT_MKFS=n -DCONFIG_FS_FATFS_EXFAT=n
                    -DCONFIG_NRF52_ANOMALY_198_WORKAROUND=y)
            if [ "$V" = r2c-mcuboot ]; then
              # the key MCUboot is built with and the image signed with: ECDSA P-256, PEM. None given: MCUboot's own
              # root-ec-p256.pem, whose private half anyone can download: test boards only
              KEY=${LR_MCUBOOT_KEY:-}
              if [ -n "$KEY" ]; then
                [ -f "$KEY" ] || { echo "LR_MCUBOOT_KEY: no file there" >&2; exit 2; }
                KEY="$(cd "$(dirname "$KEY")" && pwd -P)/$(basename "$KEY")"
                case "$KEY" in "$(git -C "$D" rev-parse --show-toplevel)"/*) echo "LR_MCUBOOT_KEY: keep the key out of this public repository" >&2; exit 2 ;; esac
              else
                echo "r2c-mcuboot: DEVELOPMENT KEY (MCUboot's public root-ec-p256.pem): for test boards, not for release" >&2
              fi
              # the image's own version (lr_smp.py state shows it per slot): the commit's yy.m.d+hhmmss
              IMGV=$(git -C "$D" log -1 --format=%cd --date=format:'%y %m %d %H%M%S' | { read -r y m d t; echo "$((10#$y)).$((10#$m)).$((10#$d))+$((10#$t))"; })
              EXTRA+=("-DEXTRA_CONF_FILE=$D/r2c_mcuboot.conf" "-DPM_STATIC_YML_FILE=$D/pm_static_r2c_mcuboot.yml"
                      # named here: by itself NCS looks for child_image/mcuboot_<CONF_FILE's suffix>.conf, and builds without
                      "-Dmcuboot_OVERLAY_CONFIG=$D/child_image/mcuboot.conf"
                      "-DCONFIG_MCUBOOT_IMGTOOL_SIGN_VERSION=\"$IMGV\"")
              [ -z "$KEY" ] || EXTRA+=("-Dmcuboot_CONFIG_BOOT_SIGNATURE_KEY_FILE=\"$KEY\"")
            fi ;;
  *) echo "unknown variant $V" >&2; exit 2 ;;
esac
# LR_MCUBOOT_NO_CONFIRM=1 ./lr.sh build r2c-mcuboot: an image that never confirms itself, in build/lr-V-noconfirm: sent as
# an update it runs once, and the next reset brings the old one back (the rollback test); never released
if [ "${LR_MCUBOOT_NO_CONFIRM:-}" = 1 ]; then
  [ "$V" = r2c-mcuboot ] || { echo "LR_MCUBOOT_NO_CONFIRM: r2c-mcuboot only" >&2; exit 2; }
  EXTRA+=(-DCONFIG_LR_MCUBOOT_TEST_NO_CONFIRM=y)
  V="$V-noconfirm"
  FWS=${FWS:-}-noconfirm
fi
# LR_ONLINE_VAD=0 / LR_BLE_LONG_INT=0: A/B rollback toggles for R2C power benchmarks (disable online/pre-codec VAD and/or long BLE interval)
if [ "${LR_ONLINE_VAD:-}" = 0 ]; then
  EXTRA+=(-DCONFIG_LR_ONLINE_VAD=n -DCONFIG_LR_PRECODEC_VAD=n)
  V="$V-novad"
  FWS=${FWS:-}-novad
fi
if [ "${LR_PRECODEC_VAD:-}" = 1 ]; then
  EXTRA+=(-DCONFIG_LR_PRECODEC_VAD=y)
fi
if [ "${LR_BLE_LONG_INT:-}" = 0 ]; then
  EXTRA+=(-DCONFIG_LR_BLE_LONG_INTERVAL=n)
  V="$V-fastble"
  FWS=${FWS:-}-fastble
fi
# LR_B2PLUS=0: rollback SPIM3 PM, bonded BLE adv/TX, Opus complexity 0, and wakeup reduction to the 0cc3ced baseline
if [ "${LR_B2PLUS:-}" = 0 ]; then
  EXTRA+=(-DCONFIG_LR_SPIM3_PM=n
          -DCONFIG_LR_BLE_BONDED_ADV_MIN=160 -DCONFIG_LR_BLE_BONDED_ADV_MAX=240
          -DCONFIG_BT_CTLR_TX_PWR_ANTENNA=8 -DCONFIG_LR_OPUS_COMPLEXITY=3
          -DCONFIG_LR_CARD_EVERY_MS=10000 -DCONFIG_LR_BATTERY_REFRESH_MS=15000
          -DCONFIG_LR_POWER_REUSE_ADC=n -DCONFIG_LR_POWER_TRACE_BATCH=n -DCONFIG_LR_MAIN_LOOP_BATT_MS=250)
  V="$V-nob2plus"
  FWS=${FWS:-}-nob2plus
fi
# LR_TX_PWR=<dBm>: override BLE TX antenna power (e.g. 0, 4, 8)
if [ -n "${LR_TX_PWR:-}" ]; then
  EXTRA+=("-DCONFIG_BT_CTLR_TX_PWR_ANTENNA=$LR_TX_PWR")
  V="$V-tx${LR_TX_PWR}"
  FWS=${FWS:-}-tx${LR_TX_PWR}
fi
# LR_CARD_ON=1 ./lr.sh build promicro-p3: phone mode with the card's supply left on (A/B of its power), in build/lr-V-cardon
if [ "${LR_CARD_ON:-}" = 1 ]; then
  EXTRA+=(-DCONFIG_LR_STORE_CARD_OFF=n)
  V="$V-cardon"
fi
# LR_DEBUG=1 ./lr.sh build V: the power-test commands (CONFIG_LR_POWER_DEBUG, CTRL 0x30), in build/lr-V-debug; never released
if [ "${LR_DEBUG:-}" = 1 ]; then
  EXTRA+=(-DCONFIG_LR_POWER_DEBUG=y)
  V="$V-debug"
  FWS=${FWS:-}-debug  # its revision says so
fi
# LR_RAW_PCM=1 ./lr.sh build V: the mic's raw PCM on the USB serial port (CONFIG_LR_RAW_PCM, lr_pcm.py), in
# build/lr-V-rawpcm; tests only, never released; not with LR_LOG (the same port)
if [ "${LR_RAW_PCM:-}" = 1 ]; then
  EXTRA+=(-DCONFIG_LR_RAW_PCM=y)
  V="$V-rawpcm"
  FWS=${FWS:-}-rawpcm
fi
# LR_LOG=1 ./lr.sh build V: logs on the USB serial port (cat /dev/cu.usbmodem*), in build/lr-V-log
if [ "${LR_LOG:-}" = 1 ]; then
  OVL="$OVL;$D/overlay/lr_log.overlay"
  EXTRA+=(-DCONFIG_CONSOLE=y -DCONFIG_UART_CONSOLE=y -DCONFIG_LOG=y -DCONFIG_LOG_PRINTK=y -DCONFIG_LOG_DEFAULT_LEVEL=3)
  V="$V-log"
fi
UF2="$D/build/lr-$V/zephyr/zephyr.uf2"
# the firmware revision clients read (DIS) and compare with the server's newest package: commit time and hash, + if
# dirty; a later commit sorts later as text (the older date-only form sorts before a same-day one)
FWV="$(git -C "$D" log -1 --format=%cd --date=format:%Y%m%d.%H%M%S)-$(git -C "$D" rev-parse --short HEAD)$(git -C "$D" diff --quiet HEAD -- . || echo +)${FWS:-}"
EXTRA+=("-DCONFIG_BT_DIS_FW_REV_STR=\"$FWV\"")

# the nice!nano bootloader PWMs P0.15, R1's buzzer, up to ~31 % (R1 r3.1 review p.10): no UF2 flash or DFU package
# for n5s till R1's own bootloader (FW-1), SWD only. ${2:-}, not $V: LR_LOG and the others above have renamed V
[ "${2:-}" != n5s ] || [ "${1:-}" = build ] || { echo "n5s: not through the nice!nano UF2 bootloader (it drives R1's buzzer); SWD only" >&2; exit 1; }
[ "${1:-} ${2:-}" != "flash r2c-mcuboot" ] || { echo "r2c-mcuboot: no UF2 bootloader; flash_r2c_mcuboot_swd.sh the first time, lr_smp.py ota after" >&2; exit 1; }
case ${1:-} in
build)
  cd "${NCS:-/opt/nordic/ncs/v2.7.0}"  # CI: NCS is a west workspace of v2.7.0
  # Native CI can select a user-owned SDK/toolchain installation; a loaded Zephyr SDK needs no launcher.
  TC=(nrfutil sdk-manager toolchain launch --ncs-version v2.7.0)
  [ -z "${LR_NCS_INSTALL_DIR:-}" ] || TC+=(--install-dir "$LR_NCS_INSTALL_DIR")
  TC+=(--); [ -z "${ZEPHYR_SDK_INSTALL_DIR:-}" ] || TC=(env)
  "${TC[@]}" west build -b xiao_ble/nrf52840/sense -d "$D/build/lr-$V" "$D" ${LR_BUILD_JOBS:+-o=-j$LR_BUILD_JOBS} -- \
    -DNCS_TOOLCHAIN_VERSION=NONE -DCONF_FILE="$D/prj_$C.conf" -DCACHED_CONF_FILE="$D/prj_$C.conf" \
    -DDTC_OVERLAY_FILE="$OVL" -DPLATFORM=nrf52840 "${EXTRA[@]}"
  [ "${2:-}" != r2c-mcuboot ] || python3 "$D/lr_mcuboot_check.py" "$D/build/lr-$V"
  ;;
pkg)
  if [ "${2:-}" = r2c-mcuboot ]; then
    B="$D/build/lr-$V/zephyr"
    [ -f "$B/app_update.bin" ] || { echo "build first: $B/app_update.bin missing" >&2; exit 1; }
    python3 "$D/lr_smp.py" pack "$B/app_update.bin" --config "$B/.config" -o "$D/build/lr-$V/lr-$V.zip"
    exit
  fi
  [ -f "$UF2" ] || { echo "build first: $UF2 missing" >&2; exit 1; }
  # sd-req 0xFFFE: any SoftDevice (the XIAO's S140 7.3.0, the ProMicro's 6.1.1); the app does not use it
  uvx adafruit-nrfutil dfu genpkg --dev-type 0x0052 --sd-req 0xFFFE --application "${UF2%.uf2}.hex" "$D/build/lr-$V/lr-$V.zip"
  ;;
flash)
  [ -f "$UF2" ] || { echo "build first: $UF2 missing" >&2; exit 1; }
  uf2drive() { for v in /Volumes/*; do [ -f "$v/INFO_UF2.TXT" ] && { echo "$v"; return; }; done; return 0; }  # XIAO-SENSE, NICENANO, ...
  if [ -z "$(uf2drive)" ]; then
    port=$(ls /dev/cu.usbmodem* 2>/dev/null | head -1) || true
    if [ -n "$port" ]; then /bin/stty -f "$port" 1200 || true  # macOS stty: GNU stty (coreutils first in PATH) has no -f
    else  # no serial port (a firmware without it): ask over Bluetooth, LR_NAME picks the board
      uv run --no-project --with bleak python "$D/lr_dfu.py" --uf2 --name "${LR_NAME:-LR-}" || { echo "no board on USB or Bluetooth" >&2; exit 1; }
    fi
    for _ in $(seq 40); do [ -n "$(uf2drive)" ] && break; sleep 0.5; done
  fi
  drive=$(uf2drive)
  [ -n "$drive" ] || { echo "bootloader drive did not show up: double-tap reset once (old firmware?)" >&2; exit 1; }
  sleep 1
  /bin/cp -X "$UF2" "$drive/" 2>/dev/null || true  # macOS cp (-X: no resource forks; GNU cp has no -X); the board reboots mid-copy, so its complaint is expected
  for _ in $(seq 40); do ls /dev/cu.usbmodem* >/dev/null 2>&1 && break; sleep 0.5; done
  echo "flashed $V via $drive: $(ls /dev/cu.usbmodem* 2>/dev/null || echo 'no serial port yet')"
  ;;
*) sed -n 2,6p "$0"; exit 2 ;;
esac
