---
type: how-to
description: "How to identify your recorder and recover an unresponsive, update-interrupted, or USB-only DIY recorder over USB with a .uf2 firmware file."
---

# Recover a recorder over USB

For routine firmware updates, use the phone app under **Me › Recorder › Firmware update** over Bluetooth.

Use USB recovery only when:
- A Bluetooth firmware update failed midway, the recorder disappeared from Bluetooth, the status light behaves abnormally, or the recorder stops responding;
- The app asks you to update over USB (for example, on `LR-P1` or a DIY board with an older `0.6.0` recovery program where Android disables Bluetooth updates for safety).

::: tip Recordings on the microSD card stay intact
Reflashing firmware over USB rewrites only the device program. **It does not delete historical recordings saved on the microSD card.** Once the recorder reconnects to your phone, unsynced audio uploads as usual.
:::

## Step 1: Identify your recorder model

Different recorder models recover in different ways. Check this table first so you don't waste time plugging in a cable or flashing the wrong file:

| Recorder model | USB drive recovery? | Where to go |
|---|---|---|
| **DIY `LR-X1`**<br>Seeed XIAO + SD module (`LR-X1-XXXX`) | **Yes**<br>Copy `.uf2` to drive | [Enter USB drive mode on LR-X1](#enter-usb-drive-mode-on-lr-x1) |
| **DIY `LR-P3` / `LR-P1`**<br>`LR-P3`: slide-switch case (`LR-P3-XXXX`)<br>`LR-P1`: no-switch board (`LR-P1-XXXX`) | **Yes**<br>Copy `.uf2` to drive | [Enter USB drive mode on LR-P3 / LR-P1](#enter-usb-drive-mode-on-lr-p3) |
| **Button / sealed LR models**<br>Card-style or no USB data port | **Not via USB drive** | Follow status triage in [Other recorders](#other-recorders) |
| **Anker Soundcore Work**<br>Magnetic bean + case (`D3200-XXXX`) | **No**<br>Never flash `.uf2` | Close maker's app or reset in case; see [Other recorders](#other-recorders) |

```mermaid
%%{init: {'flowchart': {'useMaxWidth': true, 'nodeSpacing': 18, 'rankSpacing': 28, 'padding': 8}}}%%
flowchart TD
    S["Update failed / missing / USB-only"] --> Q1{"App connects & allows BLE?"}
    Q1 -- "Yes" --> A1["No USB needed<br/>Update in app or FAQ"]
    Q1 -- "No" --> Q2{"LR-X1 / LR-P3 / LR-P1?"}
    Q2 -- "Yes" --> A2["Plug in USB first<br/>Copy matching .uf2 below"]
    Q2 -- "No" --> A3["Sealed LR: see below<br/>Anker: reset in case"]
```

## Step 2: What you need (for `LR-X1` / `LR-P3` / `LR-P1`)

Gather these three items before starting:

1. **A USB-C cable that supports data transfer**
   - Make sure it is a **data cable**, not a charging-only cable. A charging-only cable may light up the charging LED, but the computer will never show a recovery USB drive.
2. **A computer** (macOS, Windows, or Linux). Plug directly into a built-in USB port and avoid unpowered hubs when possible.
3. **The `.uf2` firmware file for your exact model**
   - Prebuilt per-model `.uf2` archives (`LR-X1.uf2`, `LR-P3.uf2`, `LR-P1.uf2`, etc.) will be published on [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) once firmware release tags are published.
   - **For now, build `zephyr.uf2` from source using the steps in the developer fallback section at the bottom**; once firmware archives are live on Releases, you will be able to download and extract your model's `.uf2` directly.

::: warning Match your exact model
`LR-X1`, `LR-P3`, and `LR-P1` use different hardware configurations — only copy the `.uf2` file built for your exact model (**do not flash `LR-P3` firmware onto an `LR-P1`**, as a board without a slide switch will read as switched off). If you accidentally copy the wrong one, you can re-enter USB drive mode and copy the correct `.uf2` file for your model.
:::

## Step 3: Put the recorder into USB recovery mode (USB drive mode)

When the recorder enters recovery mode, a new removable drive appears in Finder or File Explorer, usually containing a file named `INFO_UF2.TXT`.

::: tip Plug in first and wait 5 seconds — you may not need to open the case or press Reset
After an interrupted Bluetooth firmware update, many boards are already waiting in USB drive mode. **Connect the recorder to your computer with a data-capable USB-C cable and wait about 5 seconds first:**
- If **`XIAO-SENSE`** (`LR-X1`) or **`NICENANO`** (`LR-P3` / `LR-P1`) already appears, **skip straight to [Step 4](#step-4-copy-the-uf2-file-and-wait-for-reboot)** and copy the firmware — no disassembly or reset needed.
- Only if no drive shows up after 5 seconds should you trigger recovery mode manually below.
:::

### Enter USB drive mode on `LR-X1`

1. Keep `LR-X1` connected to your computer with a data-capable USB-C cable.
2. Locate the tiny **Reset button** next to the USB-C port.
3. **Quickly press the Reset button twice** (within about half a second).
4. Wait 1–3 seconds. A removable drive named **`XIAO-SENSE`** appears on your computer.

### Enter USB drive mode on `LR-P3`

First check the battery and slide switch: plug in the USB-C cable and charge for 1–2 minutes. Even when the slide switch is **OFF**, `LR-P3` stays awake on USB (not recording) so the USB port remains ready for firmware recovery.

If `NICENANO` does not appear automatically after 5 seconds and the recorder is frozen, an update failed midway, or software-triggered recovery is not available, enter USB drive mode manually:

1. **Open the snap-fit case**: Find the fingernail notch on the end opposite the USB-C port and gently pry off the lid (the SD card module and mic board sit on the lid side; avoid pulling on the thin wires inside).
2. **Gently move the battery aside to expose the back of the board**: Inside the assembled case, the Pro Micro board sits component-side down, with the lithium battery resting on top of its back. **Gently lift or shift the battery slightly to one side** just enough to reach the solder pads near the USB-C end — never tug on the battery leads.
3. **Check which side is facing you (critical)**: Flipping the board to the back **swaps the left and right pin columns**! Hold the board with the **USB-C port pointing UP** and match the diagram below (counting from the USB-C end, hole 3 is `GND` and hole 4 is `RST`):
   - **Back / solder side (what you see after opening the lid and shifting the battery, no silkscreen labels, USB-C at top)**: `GND` (hole 3) and `RST` (hole 4) are on the **LEFT column**. The right column holds microphone/signal pads — do NOT short them.
   - **Front / component side (board removed from the case, silkscreen labels facing up, USB-C at top)**: `GND` (hole 3) and `RST` (hole 4) are on the **RIGHT column**.

<svg viewBox="0 0 600 238" role="img" aria-label="LR-P3 board back vs front reset pad orientation diagram with USB-C pointing up" style="width:100%;max-width:580px;height:auto;display:block;margin:14px auto;border-radius:10px;border:1px solid #d0d7de;background:#f8fafc;">
  <rect x="0" y="0" width="600" height="238" rx="10" fill="#f8fafc"/>
  <line x1="300" y1="14" x2="300" y2="224" stroke="#cbd5e1" stroke-dasharray="4 4"/>
  <!-- Left Panel: Back (Solder side seen after opening lid) -->
  <text x="150" y="24" text-anchor="middle" font-size="12.5" font-weight="700" fill="#0f172a">Back side (inside opened case)</text>
  <text x="150" y="40" text-anchor="middle" font-size="10.5" fill="#475569">USB-C up · Reset pads on LEFT</text>
  <rect x="112" y="54" width="76" height="156" rx="8" fill="#ffffff" stroke="#64748b" stroke-width="1.5"/>
  <rect x="132" y="47" width="36" height="14" rx="3" fill="#cbd5e1" stroke="#475569" stroke-width="1.2"/>
  <text x="150" y="57" text-anchor="middle" font-size="8.5" font-weight="700" fill="#1e293b">USB-C</text>
  <!-- Left column of Back = B+, hole2, GND, RST, hole5 -->
  <circle cx="122" cy="76" r="4.5" fill="#fef3c7" stroke="#d97706" stroke-width="1.5"/>
  <circle cx="122" cy="96" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <circle cx="122" cy="116" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="122" cy="136" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="122" cy="156" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <!-- Right column of Back = signal pads -->
  <circle cx="178" cy="76" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="96" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="116" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="136" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="178" cy="156" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <!-- Labels for Back -->
  <text x="104" y="80" text-anchor="end" font-size="10" font-weight="700" fill="#b45309">1: B+ (avoid)</text>
  <text x="104" y="120" text-anchor="end" font-size="10.5" font-weight="700" fill="#15803d">3: GND</text>
  <text x="104" y="140" text-anchor="end" font-size="10.5" font-weight="700" fill="#15803d">4: RST</text>
  <path d="M 110 116 L 106 116 L 106 136 L 110 136" fill="none" stroke="#16a34a" stroke-width="1.8"/>
  <text x="104" y="159" text-anchor="end" font-size="9.5" font-weight="700" fill="#15803d">Tap 2× fast</text>
  <text x="196" y="120" text-anchor="start" font-size="9.5" fill="#64748b">Signal pads</text>
  <text x="196" y="134" text-anchor="start" font-size="9.5" fill="#64748b">(do not short)</text>
  <text x="150" y="192" text-anchor="middle" font-size="9.5" fill="#64748b">(shift battery)</text>
  <!-- Right Panel: Front (Component / silkscreen side) -->
  <text x="450" y="24" text-anchor="middle" font-size="12.5" font-weight="700" fill="#0f172a">Front side (silkscreen labels)</text>
  <text x="450" y="40" text-anchor="middle" font-size="10.5" fill="#475569">USB-C up · Reset pads on RIGHT</text>
  <rect x="412" y="54" width="76" height="156" rx="8" fill="#ffffff" stroke="#64748b" stroke-width="1.5"/>
  <rect x="432" y="47" width="36" height="14" rx="3" fill="#cbd5e1" stroke="#475569" stroke-width="1.2"/>
  <text x="450" y="57" text-anchor="middle" font-size="8.5" font-weight="700" fill="#1e293b">USB-C</text>
  <!-- Left column of Front = signal pads -->
  <circle cx="422" cy="76" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="96" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="116" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="136" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <circle cx="422" cy="156" r="4" fill="#f1f5f9" stroke="#cbd5e1" stroke-width="1.2"/>
  <!-- Right column of Front = B+, hole2, GND, RST, hole5 -->
  <circle cx="478" cy="76" r="4.5" fill="#fef3c7" stroke="#d97706" stroke-width="1.5"/>
  <circle cx="478" cy="96" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <circle cx="478" cy="116" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="478" cy="136" r="5" fill="#dcfce7" stroke="#16a34a" stroke-width="2"/>
  <circle cx="478" cy="156" r="4" fill="#e2e8f0" stroke="#94a3b8" stroke-width="1.2"/>
  <!-- Labels for Front -->
  <text x="496" y="80" text-anchor="start" font-size="10" font-weight="700" fill="#b45309">1: B+ (avoid)</text>
  <text x="496" y="120" text-anchor="start" font-size="10.5" font-weight="700" fill="#15803d">3: GND</text>
  <text x="496" y="140" text-anchor="start" font-size="10.5" font-weight="700" fill="#15803d">4: RST</text>
  <path d="M 490 116 L 494 116 L 494 136 L 490 136" fill="none" stroke="#16a34a" stroke-width="1.8"/>
  <text x="496" y="159" text-anchor="start" font-size="9.5" font-weight="700" fill="#15803d">Tap 2× fast</text>
  <text x="404" y="120" text-anchor="end" font-size="9.5" fill="#64748b">Signal pads</text>
  <text x="404" y="134" text-anchor="end" font-size="9.5" fill="#64748b">(do not short)</text>
  <text x="450" y="192" text-anchor="middle" font-size="9.5" fill="#64748b">(bare board)</text>
</svg>

4. **Double-tap reset on the board**: Keeping your data-capable USB-C cable plugged into the computer, use metal tweezers or a short jumper wire to **briefly touch hole 3 (`GND`) and hole 4 (`RST`) together twice in a row** (within half a second, releasing immediately after each tap; if your board has a small Reset button, double-press that instead).
5. Wait 1–3 seconds. A removable drive named **`NICENANO`** appears on your computer.

::: warning Safety notes
- **Do not hold `RST` connected to `GND`.** Keeping them shorted holds the board in reset; it must be two quick taps.
- Touch only holes 3 and 4 (`GND` and `RST`). **Keep tweezers away from the battery positive pad (`B+`, hole 1)** right next to the USB-C metal shell, and never pull on wires when moving the battery aside.
:::

## Step 4: Copy the `.uf2` file and wait for reboot

1. Open the **`XIAO-SENSE`** (`LR-X1`) or **`NICENANO`** (`LR-P3` / `LR-P1`) drive on your computer.
2. **Drag and drop** (or copy and paste) the matching `.uf2` file into that drive.
3. **Do not unplug the USB cable while copying.**
4. After a few seconds, the recorder finishes writing and **restarts automatically**. The removable drive disappears on its own — this means flashing succeeded.

::: tip "Disk Not Ejected Properly" on macOS is normal
Right as the `.uf2` finishes copying, the recorder reboots immediately into the new firmware. macOS may show a "Disk Not Ejected Properly" alert or a copy error at the very end. As long as the indicator light behaves normally after unplugging the cable or flipping the switch on, you can dismiss the alert.
:::

## Step 5: Check the status light and reconnect in the app

1. **Check the indicator light** (on `LR-P3`, lay the battery flat without pinching wires, snap the lid back on, and flip the slide switch **ON** steadily for at least 0.5 seconds):

| Status | `LR-P3` (red LED) | `LR-X1` (RGB LED) |
|---|---|---|
| Starting up | Steady for 1 s | Red → Green → Blue → White |
| Not bound yet | 1 blink / 1 s | Blinking blue |
| Recording (phone connected) | 1 blink / 3 s | Steady blue |
| Recording (card only) | 2 blinks / 3 s | Steady red |
| Card error / no card | 3 blinks / 3 s | Check card status in app |
| Charging on USB | Blue LED on | Blinking green |

2. **Reconnect in the AllDayRec app**:
   - Open **Me › Recorder** in the app.
   - Your recorder's Bluetooth name (`LR-X1-XXXX`, `LR-P3-XXXX`, or `LR-P1-XXXX`) is tied to the chip and stays the same after reflashing.
   - If a previously bound phone won't reconnect, forget the recorder in your phone's Bluetooth settings (on iPhone: **Settings › Bluetooth › device name › Forget This Device**) and bind again. See [How to bind a recorder](./bind-recorder.md).
3. **Check the storage card and past recordings**:
   - Historical recordings live on the microSD card and are not erased by USB firmware recovery.
   - If the app reports "Not formatted" or "Not readable", or `LR-P3`'s red light blinks 3 times every 3 seconds, the issue is the storage card itself rather than firmware — see [Troubleshooting: card issues](./troubleshooting.md#the-card-says-not-formatted).

## Other recorders

If your recorder is not an `LR-X1`, `LR-P3`, or `LR-P1`, do not try to drag an open-source `.uf2` file onto it over USB:

- **Button-equipped / sealed LR recorders**:
  - **Routine updates & pairing resets**: For normal updates, use **Me › Recorder › Firmware update** in the app (blocked below 20% battery by default to prevent mid-update power loss). For pairing issues or switching phones, charge the recorder and **hold the button for 10 seconds** to reset Bluetooth pairings — **re-binding with your original account keeps recordings intact** (recordings are erased only if you confirm binding with a different account). On iPhone, remember to forget the device in **Settings › Bluetooth** before re-binding.
  - **What to do after an interrupted update**:
    1. **The recorder still connects / appears in the app**: retry the Bluetooth firmware update directly from the app.
    2. **The recorder disappeared from Bluetooth or stays unreachable when tapping update**:
       - Newer dual-slot firmware automatically rolls back to the previous working version after a reboot or power cycle if the new image does not start cleanly.
       - If your device is a DIY board with a USB data port, connect it to a computer and follow Steps 2–5 on this page.
       - If your device is a **sealed model without a USB data port**, let the battery drain completely so the hardware resets on its own, then recharge and try connecting again; if it still does not respond, see the developer fallback below or contact the maker.
- **Anker Soundcore Work (`D3200`)**:
  - This is commercial hardware from Anker and **cannot be flashed with AllDayRec open-source firmware over USB**.
  - If it won't connect or stops responding, first force-quit Anker's official app (or turn off its Bluetooth permission) and check battery level. If it still doesn't respond, place it in its charging case and follow Anker's official reset procedure or check updates in Anker's app. For daily usage tips, see [How to bind a recorder: Anker Soundcore Work](./bind-recorder.md#anker-soundcore-work).

## Frequently asked questions

### No `XIAO-SENSE` or `NICENANO` drive appears when plugged in

Check these in order:

1. **Try a different USB-C cable that you know transfers data.** This is the #1 cause: charging-only cables power the charging LED without connecting data lines.
2. **Plug directly into another port on your computer** instead of an unpowered hub or adapter.
3. **Check your double-tap timing and board side.** A single tap only restarts the board normally — you need **two quick taps** within half a second. On an opened `LR-P3` (back side facing you), double-check that you are touching holes 3 and 4 on the **LEFT** column.
4. **Charge for a few minutes first.** A deeply discharged battery may need 3–5 minutes on USB before the board responds reliably.

### macOS warned "Disk Not Ejected Properly" — did flashing fail?

No. As soon as the recorder receives the last chunk of the `.uf2` file, it disconnects the USB drive and reboots into the new firmware before macOS can finish a standard eject. As long as the status light starts blinking normally after unplugging the cable or flipping the switch on, and the app can connect, recovery succeeded.

### I copied the wrong model's `.uf2` file by mistake

You can double-tap Reset (`LR-X1`) or double-short `RST` + `GND` (`LR-P3`) to bring back the USB drive, then copy the correct `.uf2` file for your model.

### Still no drive and no response after trying everything

If multiple data cables, direct computer ports, charging, and repeated double-tap resets still produce no removable drive, the board's recovery program may be missing or damaged (for example, on a brand-new bare board), or there may be a loose solder joint or power fault. Expand the developer fallback section below or inspect the board against the hardware guide.

::: details Developer & advanced fallback (build from source / CLI flashing / blank boards)

This section is intended for developers building firmware from source or recovering bare boards; everyday users do not need it.

- **Build `.uf2` firmware from source** (requires nRF Connect SDK v2.7.0):
  - `LR-X1`: `cd firmware/devkit && ./lr.sh build sdmod` (output: `build/lr-sdmod/zephyr/zephyr.uf2`)
  - `LR-P3`: `cd firmware/devkit && ./lr.sh build promicro-p3` (output: `build/lr-promicro-p3/zephyr/zephyr.uf2`)
  - `LR-P1`: `cd firmware/devkit && ./lr.sh build promicro` (output: `build/lr-promicro/zephyr/zephyr.uf2`)
  - Once built, drag `zephyr.uf2` onto the recovery USB drive on macOS, Windows, or Linux.
- **Triggering USB drive mode from the CLI without opening the `LR-P3` case (macOS only; requires running `./lr.sh build` first)**:
  - About 10 seconds after boot, a running firmware enables its USB serial port. Opening that port at **1200 baud** automatically reboots the board into USB drive mode, or you can run the helper script on macOS:
    - `LR-X1`: `cd firmware/devkit && ./lr.sh flash sdmod`
    - `LR-P3`: `cd firmware/devkit && ./lr.sh flash promicro-p3`
    - `LR-P1`: `cd firmware/devkit && ./lr.sh flash promicro`
  - If the running firmware has no USB serial port but still advertises over Bluetooth, `./lr.sh flash` falls back to asking the board over Bluetooth (`lr_dfu.py --uf2`) to reboot into USB drive mode.
- **Missing/damaged recovery program or custom boards without USB drive mode**:
  - Requires flashing over an SWD debug probe (including dual-slot MCUboot setups). See the engineering docs in the repository:
    - Firmware build, flash & dual-slot MCUboot reference: [`firmware/devkit/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/devkit/README.md)
    - `LR-P3` pinout, stack-up & hardware caution zones: [`hardware/lr-p3/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/hardware/lr-p3/README.md)
    - Custom board bootloader notes: [`firmware/bootloader-r2c/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/bootloader-r2c/README.md)

:::

## Related pages

- [How to bind a recorder](./bind-recorder.md): first-time pairing, keeping recordings when switching phones, resetting pairings, and Anker Soundcore Work.
- [How to troubleshoot common problems](./troubleshooting.md): storage card errors ("Not formatted" / "Not readable"), server connection issues, and more.
- [Recorder hardware](../reference/hardware.md): `LR-X1` / `LR-P3` specs, switch behavior, and LED blink codes.
