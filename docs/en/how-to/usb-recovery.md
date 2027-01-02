---
type: how-to
description: "How to tell which recorder you have and recover an unresponsive or bricked DIY recorder over USB with an official .uf2 firmware file."
---

# Recover a recorder over USB

For routine firmware updates, use the phone app under **Me › Recorder › Firmware update** over Bluetooth.

Use USB recovery only when **Bluetooth cannot connect, a firmware update was interrupted midway, the status light behaves abnormally, or the recorder stops responding**.

::: tip Recordings on the microSD card stay intact
Reflashing firmware over USB rewrites only the device program. **It does not delete historical recordings saved on the microSD card.** Once the recorder reconnects to your phone, unsynced audio uploads as usual.
:::

## Step 1: Identify your recorder model

Different recorder models recover in different ways. Check this table first so you don't waste time plugging in a cable or flashing the wrong file:

| Recorder model | USB drive recovery? | Where to go |
|---|---|---|
| **DIY `LR-X1`**<br>Seeed XIAO + SD module (`LR-X1-XXXX`) | **Yes**<br>Copy `.uf2` to drive | [Enter USB drive mode on LR-X1](#enter-usb-drive-mode-on-lr-x1) |
| **DIY `LR-P3`**<br>3D-printed case + slide switch (`LR-P3-XXXX`) | **Yes**<br>Copy `.uf2` to drive | [Enter USB drive mode on LR-P3](#enter-usb-drive-mode-on-lr-p3) |
| **Button / sealed LR models**<br>Card-style or no USB data port | **Not via USB drive** | Button reset or Bluetooth update; see [Other recorders](#other-recorders) |
| **Anker Soundcore Work**<br>Magnetic bean + case (`D3200-XXXX`) | **No**<br>Never flash `.uf2` | Close maker's app or reset in case; see [Other recorders](#other-recorders) |

```mermaid
%%{init: {'flowchart': {'useMaxWidth': true, 'nodeSpacing': 18, 'rankSpacing': 28, 'padding': 8}}}%%
flowchart TD
    S["Won't connect / failed"] --> Q1{"App connects?"}
    Q1 -- "Yes" --> A1["No USB needed<br/>Update in app"]
    Q1 -- "No" --> Q2{"LR-X1 / LR-P3?"}
    Q2 -- "Yes" --> A2["USB drive mode<br/>Copy .uf2 below"]
    Q2 -- "No" --> A3["Sealed LR: BLE/key<br/>Anker: reset in case"]
```

## Step 2: What you need (for `LR-X1` / `LR-P3`)

Gather these three items before starting:

1. **A USB-C cable that supports data transfer**
   - Make sure it is a **data cable**, not a charging-only cable. A charging-only cable may light up the charging LED, but the computer will never show a recovery USB drive.
2. **A computer** (macOS, Windows, or Linux). Plug directly into a built-in USB port and avoid unpowered hubs when possible.
3. **The official `.uf2` firmware file for your exact model**
   - Download the firmware archive for your model from [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases), extract it, and locate the `.uf2` file:
     - `LR-X1` uses `LR-X1.uf2`
     - `LR-P3` uses `LR-P3.uf2`
   - If you built the firmware from source yourself, the file is `zephyr.uf2` inside the build output folder.

::: warning Match your exact model
`LR-X1` and `LR-P3` use different hardware wiring. Only copy the `.uf2` file built for your model. If you accidentally copy the wrong one, it won't permanently harm the board — enter USB drive mode again and copy the right `.uf2` file.
:::

## Step 3: Put the recorder into USB recovery mode (USB drive mode)

When the recorder enters recovery mode, a new removable drive appears in Finder or File Explorer, usually containing a file named `INFO_UF2.TXT`.

### Enter USB drive mode on `LR-X1`

1. Connect `LR-X1` to your computer with a data-capable USB-C cable.
2. Locate the tiny **Reset button** next to the USB-C port.
3. **Quickly press the Reset button twice** (within about half a second).
4. Wait 1–3 seconds. A removable drive named **`XIAO-SENSE`** appears on your computer.

### Enter USB drive mode on `LR-P3`

First check the battery and slide switch: plug in the USB-C cable and charge for 1–2 minutes. Even when the slide switch is **OFF**, `LR-P3` stays awake on USB (not recording) so the USB port remains ready for firmware recovery.

If the firmware is frozen or a Bluetooth update failed midway, enter USB drive mode manually:

1. **Open the snap-fit case**: Find the fingernail notch on the end opposite the USB-C port and gently pry off the lid (avoid pulling on the thin wires inside).
2. **Keep the recorder plugged into the computer** with your data-capable USB-C cable.
3. **Double-tap reset on the board**:
   - Locate the two adjacent pads labeled **`RST`** and **`GND`** on the Pro Micro board (counting from the USB-C end, right column hole 3 is `GND` and hole 4 is `RST`; if your board has a small Reset button, double-press that instead).
   - Using metal tweezers or a short jumper wire, **briefly touch `RST` and `GND` together twice in a row** (within half a second), releasing immediately after each tap.
4. Wait 1–3 seconds. A removable drive named **`NICENANO`** appears on your computer.

::: warning Safety notes
- **Do not hold `RST` connected to `GND`.** Keeping them shorted holds the board in reset; it must be two quick taps.
- Keep tweezers away from the battery positive pad (`B+`) right next to the USB-C metal shell to avoid shorting the battery.
:::

## Step 4: Copy the `.uf2` file and wait for reboot

1. Open the **`XIAO-SENSE`** (`LR-X1`) or **`NICENANO`** (`LR-P3`) drive on your computer.
2. **Drag and drop** (or copy and paste) the matching `.uf2` file into that drive.
3. **Do not unplug the USB cable while copying.**
4. After a few seconds, the recorder finishes writing and **restarts automatically**. The removable drive disappears on its own — this means flashing succeeded.

::: tip "Disk Not Ejected Properly" on macOS is normal
Right as the `.uf2` finishes copying, the recorder reboots immediately into the new firmware. macOS may show a "Disk Not Ejected Properly" alert or a copy error at the very end. As long as the recorder restarts and its indicator light behaves normally, you can dismiss the alert.
:::

## Step 5: Check the status light and reconnect in the app

1. **Check the indicator light** (on `LR-P3`, make sure the slide switch is flipped **ON** and steady for at least 0.5 seconds):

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
   - Your recorder's Bluetooth name (`LR-X1-XXXX` or `LR-P3-XXXX`) is tied to the chip and stays the same after reflashing.
   - If a previously bound phone won't reconnect, forget the recorder in your phone's Bluetooth settings (on iPhone: **Settings › Bluetooth › device name › Forget This Device**) and bind again. See [How to bind a recorder](./bind-recorder.md).
3. **Check the storage card and past recordings**:
   - Historical recordings live on the microSD card and are not erased by USB firmware recovery.
   - If the app reports "Not formatted" or "Not readable", or `LR-P3`'s red light blinks 3 times every 3 seconds, the issue is the storage card itself rather than firmware — see [Troubleshooting: card issues](./troubleshooting.md#the-card-says-not-formatted).

## Other recorders

If your recorder is not an `LR-X1` or `LR-P3`, do not try to drag an open-source `.uf2` file onto it over USB:

- **Button-equipped / sealed LR recorders**:
  - For normal updates, use **Me › Recorder › Firmware update** in the app (updates are paused below 20% battery by default to prevent mid-update power loss).
  - For pairing issues or switching phones, charge the recorder and **hold the button for 10 seconds** to reset Bluetooth pairings (recordings remain on the recorder; remember to forget the device in iPhone Bluetooth settings before re-binding).
  - Sealed recorders without a USB data port or using Bluetooth-first recovery stay recoverable over Bluetooth — charge the recorder, bring it near your phone, and retry the firmware update from the app instead of plugging it into a computer.
- **Anker Soundcore Work (`D3200`)**:
  - This is commercial hardware from Anker and **cannot be flashed with AllDayRec open-source firmware over USB**.
  - If it won't connect or stops responding, first force-quit Anker's official app (or turn off its Bluetooth permission) and check battery level. If it still doesn't respond, place it in its charging case and follow Anker's official reset procedure or check updates in Anker's app. For daily usage tips, see [How to bind a recorder: Anker Soundcore Work](./bind-recorder.md#anker-soundcore-work).

## Frequently asked questions

### No `XIAO-SENSE` or `NICENANO` drive appears when plugged in

Check these in order:

1. **Try a different USB-C cable that you know transfers data.** This is the #1 cause: charging-only cables power the charging LED without connecting data lines.
2. **Plug directly into another port on your computer** instead of an unpowered hub or adapter.
3. **Check your double-tap timing.** A single tap only restarts the board normally. You need **two quick taps** within about half a second.
4. **Charge for a few minutes first.** A deeply discharged battery may need 3–5 minutes on USB before the board responds reliably.

### macOS warned "Disk Not Ejected Properly" — did flashing fail?

No. As soon as the recorder receives the last chunk of the `.uf2` file, it disconnects the USB drive and reboots into the new firmware before macOS can finish a standard eject. If the status light starts blinking normally and the app sees the recorder, recovery succeeded.

### I copied the wrong model's `.uf2` file by mistake

No permanent harm is done to the recovery bootloader on `LR-X1` or `LR-P3`. Double-tap Reset (`LR-X1`) or double-short `RST` + `GND` (`LR-P3`) to bring back the USB drive, then copy the correct `.uf2` file for your model.

### Still no drive and no response after trying everything

If multiple data cables, direct computer ports, charging, and repeated double-tap resets still produce no removable drive, the board may have a missing/corrupted bootloader (for example, a brand-new bare board) or a soldering/power fault. Expand the developer fallback section below or inspect the board against the hardware guide.

::: details Developer & advanced fallback (CLI flashing / blank boards)

This section is intended for developers building firmware from source or recovering bare boards; everyday users do not need it.

- **Triggering USB drive mode without opening the `LR-P3` case (when firmware is still running)**:
  - About 10 seconds after boot, the firmware enables its USB serial port. Opening that port at **1200 baud** automatically reboots the board into USB drive mode, or you can run the helper script from the repository:
    - `LR-X1`: `cd firmware/devkit && ./lr.sh flash sdmod`
    - `LR-P3`: `cd firmware/devkit && ./lr.sh flash promicro-p3`
  - If the running firmware has no USB serial port but still advertises over Bluetooth, `lr.sh flash` falls back to asking the board over Bluetooth (`lr_dfu.py --uf2`) to reboot into USB drive mode.
- **Missing/corrupted bootloader or custom boards without USB drive mode**:
  - Requires flashing over an SWD debug probe. See the engineering docs in the repository:
    - Firmware build & flash reference: [`firmware/devkit/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/devkit/README.md)
    - `LR-P3` pinout & hardware caution zones: [`hardware/lr-p3/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/hardware/lr-p3/README.md)
    - Custom board bootloader notes: [`firmware/bootloader-r2c/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/firmware/bootloader-r2c/README.md)

:::

## Related pages

- [How to bind a recorder](./bind-recorder.md): first-time pairing, keeping recordings when switching phones, resetting pairings, and Anker Soundcore Work.
- [How to troubleshoot common problems](./troubleshooting.md): storage card errors ("Not formatted" / "Not readable"), server connection issues, and more.
- [Recorder hardware](../reference/hardware.md): `LR-X1` / `LR-P3` specs, switch behavior, and LED blink codes.
