---
type: how-to
description: "Pair an LR recorder or Anker Soundcore Work, identify a nearby recorder and keep recordings safe when switching phones."
---

# How to bind a recorder

An LR recorder such as [LR-P3](../reference/hardware.md) can upload while your phone is nearby and store audio for later when the phone is away. For the [Anker Soundcore Work](#anker-soundcore-work), follow the separate instructions below.

## Bind

1. In the app, open **我的 › 录音设备** (Me › Recorder) and tap **添加录音设备** (Add recorder).
2. The page lists the permissions you haven't granted yet (Bluetooth or "附近的设备" (Nearby devices), notifications, running in the background). Allow each one.
3. Turn the recorder on (plugging in the charging cable is enough). Nearby recorders show up in the list. The name is printed on the recorder; when several are nearby, the one with the strongest signal is marked "最近" (Nearest).
4. If several unbound LR recorders appear, tap **响一下** (Ring) to make one sound for 5 seconds without pairing. Tap **绑定** (Bind) next to the right one.

**New LR firmware** binds the recorder to your account. Sign in online over HTTPS once on each phone to get its certificate. With a valid certificate the phone can reconnect offline. Another account cannot connect while the recorder is bound.

**Older LR firmware** uses ordinary Bluetooth pairing, even offline. If another phone is connected, disconnect it first. The Anker D3200 also connects directly and keeps its original manufacturer binding.

## Change phones or accounts

For a new phone, sign in to the same account first. If a new LR recorder needs to be paired again, hold its button for 10 seconds. This clears Bluetooth pairings and keeps the recordings until you bind again. Using the same account and server key preserves them.

**A different account or a changed server signing key will erase all recordings on the recorder once you confirm and authentication succeeds.** Sync anything you need first. If you expected to keep the recordings, cancel and check the account and server before continuing.

## Find nearby recorders, aliases, and OTA updates

- **Find other nearby recorders**: from the **录音设备** (Recorder) page, open **查找附近其他设备** (Find other nearby recorders; **查找附近设备**, Find nearby recorders, before one is bound) to locate nearby open-source recorders by signal strength, ring an unbound recorder or one connected to this phone, and set custom aliases.
- **BLE firmware updates (OTA) and low-battery guard**: firmware updates run over BLE from **录音设备 › 固件更新** (Recorder › Firmware update), with live progress on the iPhone lock screen and Dynamic Island. Below 20% battery, the app blocks OTA by default to prevent mid-update power loss (with an explicit override if needed). Open-source recorders sync audio and receive firmware updates over BLE; USB is used for charging and CDC serial logs.

## Remove a recorder

On the **录音设备** (Recorder) page, open the recorder and choose **移除这台设备** (Remove this recorder). This phone stops connecting to it. Recordings on the recorder stay intact, and other phones signed in to this account are unaffected.

- To pair it again or hand it to someone else: hold the recorder button for 10 seconds until the green light breathes.
- If you cannot hold the button: connect the recorder, then choose **重置设备蓝牙配对** (Reset recorder Bluetooth pairing) under **设备诊断** (Device diagnostics). It forgets the phones paired with it and keeps its recordings.
- iPhone: the app can't delete the system's own pairing record. After resetting, go to **Settings › Bluetooth › device name › Forget This Device**. To bind the recorder to this iPhone again later, you must forget it there first.

## Anker Soundcore Work

The iPhone app and the Android app (1.5.5 and later) both connect directly to the Anker Soundcore Work (D3200).

Finish syncing in the manufacturer's app, then quit that app or turn off its Bluetooth permission. The recorder connects to one phone at a time. While the other app is connected, the recorder may be missing from the list or marked "正连着其他手机" (Connected to another phone). Recordings synced by the manufacturer's app are deleted from the recorder.

1. Open **添加录音设备** (Add recorder) and allow the permissions, as in steps 1 and 2 of [Bind](#bind).
2. The bean shows up in the list as `D3200-XXXX`, marked "已绑定厂商 App" (Bound to its maker's app) or "未绑定厂商 App" (Not bound to its maker's app). Tap **绑定** (Bind) next to it.

The binding is kept on this phone only. From then on:

- Since 1.9.1, connecting, reconnecting, restarting the app and finishing a fast transfer leave the bean's recording state unchanged. Use its button or tap **Start recording** on the **Recorder** page while connected.
- During recording, choose **Stop recording**, **Pause 15 min** or **Pause 1 hour**. The lock screen and notification pause for 5 minutes. Recording resumes automatically when the pause ends, even after an app restart, or once reconnected if out of range. **Stop recording** cancels the timer.
- Stop leaves Bluetooth connected. Finished files sync automatically while idle. During recording, the app shows how much is waiting until you stop.
- With the phone away, the audio stays on the bean. Once the phone is back, it fills in what is missing from the file the bean is recording while it records (Android app 1.5.9 and later, and the iPhone app); finished files are fetched after you stop recording. Only files recorded after the bean was first bound to this account are fetched; binding it again (another phone, or after an unbind) is not a first binding, so what it recorded in between is fetched too. What the server has already (another phone sent it, say) is not fetched or sent again.
- While the bean is not recording, you can tap **Wi‑Fi 快传** (Wi‑Fi fast transfer) on the **录音设备** (Recorder) page, on iPhone and Android alike: the bean opens a hotspot, the phone joins it to fetch the audio not sent yet, fast, then goes back to Bluetooth without starting a recording. The phone asks whether to join the bean's network; stay on that page while it transfers. Below 30% battery the bean opens no hotspot.
- While the 实时 (Live) page is open, the phone keeps up with what is said now: if it missed 1 minute or less while away, that is filled first and then it goes on live; a longer gap is filled after the page closes (this also needs server v0.4.0).
- Files the server has in full are deleted from the bean, one at a time, only while the bean is not recording.

The **录音设备** (Recorder) page has no live listening or firmware update for a bean.

Removing it only makes this phone stop connecting to the bean. Nothing changes on the bean: its button still records, the manufacturer's app can still connect, and recordings not fetched yet stay on the bean.

## Old recordings on the card after a phone change

With older LR firmware, when the recorder is bound to another phone (or bound again after an unbind), that phone reads all the recordings still on the card and uploads what the server does not have yet: a recorder's audio belongs to the account from the first time it was bound to it. What the server has already (the old phone sent it) is not uploaded again; files read and sent are deleted from the card.

Audio recorded before that first binding (the recorder was someone else's, say) is not uploaded, and those files stay on the card.

If you don't have a recorder, you can build an LR-P3 yourself by following [`hardware/lr-p3/README.md`](https://github.com/suyiiyii/alldayrec/blob/main/hardware/lr-p3/README.md).
