<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, useTemplateRef } from "vue";
import { onBeforeRouteLeave } from "vue-router";
import { intl, t } from "../i18n";
import { storageText } from "../lib/api";
import { oggOpus } from "../lib/ogg";
import { RecordStream } from "../lib/stream";
import { verdict } from "../lib/upload";

// Two sources, one queue. The phone's microphone: every SLICE_MS the recorder is stopped and restarted, so each
// blob is a complete webm file. The BLE recorder: the Opus frames of its record stream go into Ogg pieces of
// SLICE_MS, no re-encoding. Either way each piece POSTs to /api/chunks with its own start time, the same way the
// app sends its Opus pieces.
const SLICE_MS = 20000,
  BPS = 32000;
// the record stream's service (firmware src/lr_store.h): TIME takes the page's clock (read: the card's state), CTRL
// LIST/READ, DATA what READ sends, LIVE each record as the board makes it
const FRAME_MS = 10,
  STORE = "7c3e0000-1a2b-4c5d-8e9f-6c6976657265",
  TIME = "7c3e0001-1a2b-4c5d-8e9f-6c6976657265",
  CTRL = "7c3e0002-1a2b-4c5d-8e9f-6c6976657265",
  DATA = "7c3e0003-1a2b-4c5d-8e9f-6c6976657265",
  LIVE = "7c3e0004-1a2b-4c5d-8e9f-6c6976657265";
// typed by hand, else a name of its own for this browser, kept from the first visit
const device = ref((localStorage.device ||= `web-recorder-${crypto.randomUUID().slice(0, 8)}`)),
  source = ref<"mic" | "ble">(localStorage.source === "ble" ? "ble" : "mic"),
  upload = ref(localStorage.upload !== "0"),
  log = ref(""),
  sent = ref(0),
  queued = ref(0),
  packets = ref(0),
  hw = ref(""),
  lastPiece = ref(""),
  blocked = ref(""), // why uploads stopped (an answer no retry fixes: a token, a proxy), the queue kept; "" none
  recording = ref(false);
let rec: MediaRecorder | null = null,
  stream: MediaStream | null = null,
  sending = false,
  fails = 0,
  pendingEnd: { dev: string; at: number } | null = null; // a stop's end, sent once the queue is up
const queue: { blob: Blob; start: number; device: string }[] = [];
const stat = computed(() =>
  recording.value
    ? [
        t("record.recording"),
        source.value === "ble" && t("record.packets", packets.value),
        source.value === "ble" && hw.value,
        t("record.sent", sent.value),
        t("record.queued", queued.value),
      ]
        .filter(Boolean)
        .join(" · ")
    : t("record.stopped"),
);
const note = (s: string) =>
  (log.value = (new Date().toLocaleTimeString(intl()) + " " + s + "\n" + log.value).slice(0, 4000));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function send(url: string, body?: Blob, type?: string): Promise<unknown> {
  const r = await fetch(url, {
    method: "POST",
    body,
    headers: type ? { "Content-Type": type } : {},
  });
  if (r.status === 429) {
    await sleep(20000); // server catching up
    return send(url, body, type);
  }
  if (!r.ok) {
    const body = await r.json().catch(() => null);
    const detail = body?.detail;
    throw Object.assign(new Error("HTTP " + r.status + (typeof detail === "string" ? " " + detail : "")), { status: r.status, body });
  }
  return r.json();
}
async function drain() {
  // in start order, one at a time; what the answer means (lib/upload.ts): a 5xx or no answer is tried again, a piece
  // the server cannot decode is dropped, any other 4xx stops the uploads with the queue kept until 重试上传
  if (sending || blocked.value) return;
  sending = true;
  while (queue.length && !blocked.value) {
    const { blob, start, device: dev } = queue[0];
    try {
      await send(
        `/api/chunks?device=${encodeURIComponent(dev)}&start=${start}`,
        blob,
        blob.type.split(";")[0],
      );
      queue.shift();
      sent.value++;
      fails = 0;
    } catch (e) {
      const x = e as Error & { status?: number; body?: unknown },
        v = x.status ? verdict(x.status, x.body) : "retry";
      if (v === "bad") {
        queue.shift();
        note(t("record.badAudio", { at: new Date(start).toLocaleTimeString(intl()) }));
      } else if (v === "retry") {
        fails++;
        note(t("record.uploadFailed", { error: x.message, s: Math.min(fails, 6) * 5 }));
        await sleep(Math.min(fails, 6) * 5000);
      } else {
        blocked.value = t(v === "auth" ? "record.authFailed" : "record.refused", { error: x.message });
        note(blocked.value);
      }
    }
    queued.value = queue.length;
  }
  sending = false;
}
function enqueue(blob: Blob, start: number) {
  if (lastPiece.value) URL.revokeObjectURL(lastPiece.value);
  lastPiece.value = URL.createObjectURL(blob); // the newest piece, to listen to on the page
  if (!upload.value) return;
  queue.push({ blob, start, device: target() });
  queued.value = queue.length;
  void drain();
}
// the BLE recorder's audio goes up as the board's own name (LR-P1-BDAE), whatever the device field says; cleaned as the app does
const target = () => (source.value === "ble" && ble?.name?.replace(/[^A-Za-z0-9._-]/g, "_")) || device.value;
function piece(): MediaRecorder {
  const r = new MediaRecorder(stream!, {
      mimeType: "audio/webm;codecs=opus",
      audioBitsPerSecond: BPS,
    }),
    start = Date.now();
  r.ondataavailable = (e) => e.data.size && enqueue(e.data, start);
  r.onerror = (e) => note(t("record.error", { error: String((e as ErrorEvent).error ?? e) }));
  r.start();
  setTimeout(() => {
    if (rec === r) {
      r.stop();
      rec = piece();
    }
  }, SLICE_MS);
  return r;
}
async function startMic() {
  stream = await navigator.mediaDevices.getUserMedia({
    audio: {
      channelCount: 1,
      echoCancellation: false,
      noiseSuppression: false,
      autoGainControl: false,
    },
  });
  // stopped, or the page left, while the permission prompt was open: no recorder (it would leave an empty piece)
  if (!recording.value) return stream.getTracks().forEach((t) => t.stop());
  const track = stream.getAudioTracks()[0];
  track.onended = () => note(t("record.micEnded"));
  rec = piece();
  note(t("record.started", { mic: track.label, settings: JSON.stringify(track.getSettings()) }));
}

// --- BLE recorder: the page follows its record stream (firmware src/lr_store.h, lib/stream.ts) from where it is when
// the page connects; a lost notify, or the time the link was down, is READ from the card. The board has no clock: the
// page writes its own (TIME) on connect and every 10 minutes, the board puts it into the stream as a 'T' record, and
// each piece's start is the nearest 'T' + 10 ms a frame. What the board recorded before the page connected is the
// phone app's to take.
let ble: BluetoothDevice | null = null,
  ctrlCh: BluetoothRemoteGATTCharacteristic | null = null,
  clockTimer = 0,
  reading = false;
const follower = new RecordStream((frames, start) => enqueue(oggOpus(frames, FRAME_MS), start), SLICE_MS / FRAME_MS);
const replies: Uint8Array[] = [];
const bytes = (e: Event) => {
  const v = (e.target as BluetoothRemoteGATTCharacteristic).value!;
  return new Uint8Array(v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength));
};
const u32 = (b: Uint8Array, at: number) => new DataView(b.buffer, b.byteOffset).getUint32(at, true);
/** The next CTRL reply of one of `ops`, others passed over. */
async function reply(ops: number[], timeoutMs = 15000): Promise<Uint8Array> {
  for (const until = Date.now() + timeoutMs; Date.now() < until; await sleep(20)) {
    const i = replies.findIndex((r) => ops.includes(r[0]));
    if (i >= 0) return replies.splice(i, 1)[0];
  }
  throw new Error(t("record.noReply", { op: ops[0].toString(16) }));
}
async function command(...b: number[]) {
  await ctrlCh!.writeValueWithResponse(new Uint8Array(b));
}
const le32 = (n: number) => [n & 0xff, (n >>> 8) & 0xff, (n >>> 16) & 0xff, n >>> 24];
/** LIST: the files on the card with their sizes, and the one the stream goes on in. */
async function list() {
  replies.length = 0;
  await command(1);
  const files = new Map<number, number>();
  for (;;) {
    const r = await reply([0x81, 0x80]);
    if (r[0] === 0x80) return { files, open: u32(r, 2) };
    files.set(u32(r, 1), u32(r, 5));
  }
}
/** READ the followed file from where the page's bytes end, to the board's end of it. */
async function read() {
  if (reading) return;
  reading = true;
  try {
    const from = follower.end();
    await command(2, ...le32(follower.file), ...le32(from));
    await reply([0x82], 60000);
    if (follower.end() === from) note(t("record.readEmpty", { file: follower.file.toString(16) }));
  } finally {
    reading = false;
  }
}
function onLive(e: Event) {
  const b = bytes(e);
  packets.value++;
  if (follower.put(u32(b, 0), u32(b, 4), b.subarray(8)) !== null)
    void read().catch((x) => note(t("record.readFailed", { error: String(x) })));
}
const onData = (e: Event) => {
  const b = bytes(e);
  follower.put(follower.file, u32(b, 0), b.subarray(4));
};
async function connect() {
  const gatt = await ble!.gatt!.connect();
  const svc = await gatt.getPrimaryService(STORE);
  const ch = async (uuid: string, on: (e: Event) => void) => {
    const c = await svc.getCharacteristic(uuid);
    c.oncharacteristicvaluechanged = on; // assigned, not added: a reconnect hands back the same object
    await c.startNotifications();
    return c;
  };
  ctrlCh = await ch(CTRL, (e) => replies.push(bytes(e)));
  await ch(DATA, onData);
  await ch(LIVE, onLive); // before LIST: nothing the stream adds after it is missed
  const { files, open } = await list();
  if (follower.file !== open) {
    if (follower.file >= 0 && files.has(follower.file)) await read(); // the rest of the file the page had
    // the first time from where the stream is now; after a drop, all of the file it went on in while the link was down
    follower.follow(open, follower.file < 0 ? (files.get(open) ?? 0) : 0);
  }
  await read();
  await recorderState(gatt);
  clearInterval(clockTimer);
  clockTimer = window.setInterval(() => void setClock(gatt).catch(() => {}), 10 * 60000);
  note(t("record.connected", { name: ble!.name ?? "", file: open.toString(16), device: target() }));
}
/** The page's clock into the board's stream: a 'T' record there, which dates the pieces. */
async function setClock(gatt: BluetoothRemoteGATTServer) {
  const time = await (await gatt.getPrimaryService(STORE)).getCharacteristic(TIME);
  const now = new DataView(new ArrayBuffer(8));
  now.setBigUint64(0, BigInt(Date.now()), true);
  await time.writeValueWithResponse(now.buffer);
  return time;
}
/** Sets the board's clock, reads its battery and card, and tells the server, as the app does. */
async function recorderState(gatt: BluetoothRemoteGATTServer) {
  const v = await (await setClock(gatt)).readValue();
  const battery = (await (await (await gatt.getPrimaryService("battery_service")).getCharacteristic("battery_level")).readValue()).getUint8(0);
  const st = { store: v.getInt16(6, true), free_kb: v.getUint32(8, true), total_kb: v.getUint32(12, true), battery };
  const card =
    st.store === -28
      ? t("record.card.full")
      : st.store === -16
        ? t("record.card.usb")
        : st.store && !st.total_kb
          ? t("record.card.none")
          : st.store
            ? t("record.card.error")
            : t("record.card.free", { size: storageText(st.free_kb, st.total_kb) });
  hw.value = t("record.hw", { battery, card });
  await send(`/api/device-status?device=${encodeURIComponent(target())}`, new Blob([JSON.stringify(st)], { type: "application/json" }), "application/json").catch(() => {});
}
async function onDrop() {
  clearInterval(clockTimer);
  if (!recording.value) return; // stopped on purpose
  note(t("record.dropped"));
  for (let i = 1; recording.value && !ble?.gatt?.connected; i++) {
    try {
      await connect();
    } catch (e) {
      note(t("record.reconnectFailed", { error: (e as Error).message, s: Math.min(i, 6) * 5 }));
      await sleep(Math.min(i, 6) * 5000);
    }
  }
}
async function startBle() {
  ble = await navigator.bluetooth.requestDevice({ filters: [{ services: [STORE] }], optionalServices: ["battery_service"] });
  if (!recording.value) return void (ble = null); // the same, with the chooser open
  ble.addEventListener("gattserverdisconnected", () => void onDrop());
  follower.follow(-1, 0);
  packets.value = 0;
  await connect();
}

async function start() {
  localStorage.device = device.value;
  localStorage.source = source.value;
  localStorage.upload = upload.value ? "1" : "0";
  sent.value = 0;
  pendingEnd = null; // recording again carries on the conversation: no end for the last stop
  blocked.value = ""; // a start tries the kept pieces again
  recording.value = true;
  try {
    await (source.value === "ble" ? startBle() : startMic());
  } catch (e) {
    recording.value = false;
    throw e;
  }
}
async function stop() {
  const at = Date.now(),
    dev = target();
  recording.value = false;
  if (rec) {
    const r = rec;
    rec = null;
    r.stop();
    stream!.getTracks().forEach((t) => t.stop());
  }
  if (ble) {
    follower.cut(); // the last piece, while target() still names the board
    ble.gatt?.disconnect();
    ble = null;
  }
  note(t("record.stopping"));
  await sleep(500);
  while ((queue.length && !blocked.value) || sending) await sleep(500);
  if (upload.value) {
    pendingEnd = { dev, at };
    if (queue.length) note(t("record.endHeld", { n: queue.length }, queue.length));
    else await sendEnd();
  }
  note(t("record.stopped"));
}
/** The last stop's end, once none of the queue is left (it closes the conversation the server has open). */
async function sendEnd() {
  if (!pendingEnd || queue.length) return;
  const { dev, at } = pendingEnd;
  pendingEnd = null;
  await send(`/api/chunks/end?device=${encodeURIComponent(dev)}&t=${at}`).catch((e) =>
    note(t("record.endFailed", { error: e.message })),
  );
}
/** 重试上传: the kept queue goes again; after a stop, its end follows. */
async function retry() {
  blocked.value = "";
  await drain();
  if (!recording.value) await sendEnd();
}
const toggle = () =>
  recording.value ? stop() : start().catch((e) => note(t("record.startFailed", { error: String(e) })));
const onVisible = () =>
  recording.value &&
  note(t(document.hidden ? "record.hidden" : "record.visible", { n: sent.value }, sent.value));
// leaving while recording asks first: 停止并离开 stops it as 停止 does and goes (its pieces still go up, then the end),
// 继续录音, Escape or a tap outside stays. Not window.confirm: inside the app's WebView it can return false unseen.
// Answered from the buttons and cancel, not the close event: Chrome can skip that one after an Escape
// Stopped with pieces an upload refused (blocked): they are only on this page, so leaving asks too (丢掉并离开 / 留下);
// pieces still going up go on after an in-app leave, a reload or a closed tab loses them either way
const leaveDlg = useTemplateRef<HTMLDialogElement>("leaveDlg"),
  leaveKept = ref(0); // what the dialog asks about: 0 the recording, else the pieces kept on the page
let answer: ((go: boolean) => void) | null = null;
function leave(go: boolean) {
  leaveDlg.value?.close();
  if (go && recording.value) void stop();
  answer?.(go);
  answer = null;
}
onBeforeRouteLeave(() => {
  if (!recording.value && !(blocked.value && queue.length)) return;
  leaveKept.value = recording.value ? 0 : queue.length;
  answer?.(false); // a second leave while it asks: the first is dropped
  if (!leaveDlg.value!.open) leaveDlg.value!.showModal();
  return new Promise<boolean>((r) => (answer = r));
});
// a reload or a closed tab: the browser's own prompt
const onUnload = (e: BeforeUnloadEvent) => {
  if (recording.value || queue.length) e.preventDefault();
};
onMounted(() => {
  document.addEventListener("visibilitychange", onVisible);
  addEventListener("beforeunload", onUnload);
});
// whatever left the page without asking stops it too: no button would be left to
onUnmounted(() => {
  document.removeEventListener("visibilitychange", onVisible);
  removeEventListener("beforeunload", onUnload);
  if (recording.value) void stop();
});
</script>

<template>
  <div class="page">
    <div class="top">
      <div class="ctl">
        <div>
          <input v-model="device" :placeholder="t('record.device')" />
          <label
            ><input v-model="upload" type="checkbox" :disabled="recording" />{{ t("record.upload") }}</label
          >
        </div>
        <div>
          <select v-model="source" :disabled="recording">
            <option value="mic">{{ t("record.mic") }}</option>
            <option value="ble">{{ t("record.ble") }}</option>
          </select>
          <button class="btn-primary" :class="{ on: recording }" @click="toggle">
            {{ recording ? t("record.stop") : t("record.start") }}
          </button>
        </div>
      </div>
      <p class="stat">{{ stat }}</p>
      <p v-if="blocked" class="blocked">
        {{ blocked }}
        <button class="btn-ghost" @click="retry">{{ t("record.retry") }}</button>
      </p>
      <audio v-if="lastPiece" :src="lastPiece" controls></audio>
      <details>
        <summary>{{ t("record.log") }}</summary>
        <div class="log">{{ log }}</div>
      </details>
    </div>
    <iframe src="/live" :title="t('record.captions')"></iframe>
    <dialog
      ref="leaveDlg"
      class="leave"
      :aria-label="leaveKept ? t('record.leaveKeptQ', { n: leaveKept }, leaveKept) : t('record.leaveQ')"
      @cancel="leave(false)"
      @click.self="leave(false)"
    >
      <div class="in">
        <p>{{ leaveKept ? t("record.leaveKeptQ", { n: leaveKept }, leaveKept) : t("record.leaveQ") }}</p>
        <div class="acts">
          <button class="btn-ghost" @click="leave(false)">
            {{ t(leaveKept ? "record.leaveKeep" : "record.leaveStay") }}
          </button>
          <button class="btn-primary" @click="leave(true)">
            {{ t(leaveKept ? "record.leaveDrop" : "record.leaveStop") }}
          </button>
        </div>
      </div>
    </dialog>
  </div>
</template>

<style scoped>
.page {
  display: flex;
  flex-direction: column;
  height: 100vh;
}
.top {
  padding: 10px 16px 6px;
  background: var(--surface);
  border-bottom: 1px solid var(--line);
}
.ctl,
.ctl > div {
  display: flex;
  gap: 10px;
  align-items: center;
}
.ctl > div:first-child {
  flex: 1;
  min-width: 0;
}
.ctl button {
  font-size: var(--fs-md);
  white-space: nowrap;
}
.ctl button.on {
  background: var(--err);
  border-color: var(--err);
}
.ctl label {
  font-size: var(--fs-sm);
  white-space: nowrap;
}
.ctl select {
  padding: 8px 6px;
}
audio {
  width: 100%;
  height: 32px;
  margin-top: 4px;
}
.ctl input:not([type="checkbox"]) {
  padding: 8px 10px;
  flex: 1;
  min-width: 0;
}
/* a phone: the device name and 上传 on one line, the source and the button under them */
@media (max-width: 600px) {
  .ctl {
    flex-direction: column;
    align-items: stretch;
  }
  .ctl select {
    flex: 1;
    min-width: 0;
  }
}
.stat {
  color: var(--fg-2);
  font-size: var(--fs-sm);
  margin: 6px 0 0;
}
.blocked {
  color: var(--err);
  font-size: var(--fs-sm);
  margin: 6px 0 0;
}
details {
  font-size: var(--fs-xs);
  color: var(--muted);
  margin-top: 4px;
}
.log {
  font:
    12px ui-monospace,
    monospace;
  white-space: pre-wrap;
  color: var(--muted);
  max-height: 30vh;
  overflow: auto;
}
iframe {
  flex: 1;
  border: 0;
  width: 100%;
}
/* 离开吗: a small card in the middle; a phone gets it as a sheet from the bottom, as the row menu */
.leave {
  width: min(360px, calc(100% - 32px));
  padding: 0;
  border: 0;
  border-radius: var(--radius);
  background: var(--surface);
  color: var(--fg);
}
.leave::backdrop {
  background: rgb(0 0 0 / 0.4);
}
.leave .in {
  padding: var(--space-4);
}
.leave p {
  margin: 0 0 var(--space-4);
}
.acts {
  display: flex;
  justify-content: flex-end;
  gap: var(--space-2);
}
.acts .btn-primary {
  background: var(--err);
  border-color: var(--err);
}
@media (max-width: 600px) {
  .leave {
    width: 100%;
    max-width: none;
    margin: auto 0 0;
    border-radius: 16px 16px 0 0;
  }
  .leave .in {
    padding-bottom: max(var(--space-4), env(safe-area-inset-bottom));
  }
  .acts {
    flex-direction: column-reverse;
  }
  .acts button {
    min-height: 48px;
  }
}
@media (max-width: 600px) and (prefers-reduced-motion: no-preference) {
  .leave[open] {
    animation: up 0.2s ease-out;
  }
}
@keyframes up {
  from {
    transform: translateY(100%);
  }
}
</style>
