#!/usr/bin/env python3
"""The app's debug interface from a Mac (app/lib/debug_server.dart, SU-710): forwards the port over USB (Android: adb
forward, iOS: iproxy), sends the token the phone shows, and prints JSON lines an agent reads. Python's standard library
only. Turn the interface on first on the phone: 我的 › 设置 › 版本与开源许可, long press.

  appdebug.py --android --token abcd2345 state
  appdebug.py --ios --token abcd2345 call POST /bean/read '{"file": 1797057139, "from": 138019}'
  appdebug.py --ios --token abcd2345 events --kinds bean_ --until bean_wifi_done --timeout 300
  appdebug.py --android --token abcd2345 run scenario.json

`state` has a timeline (SU-722; its fields: debug_server.dart): the bean's hotspot opens and closes and the gap
between, its BLE sessions, the round before's end, the phone's heat; info_raw: the bean's latest 01/01 (hex), to see
whether its unnamed bytes count up (an uptime?).

A scenario is a JSON list of steps, run in order, each one's outcome a line:
  {"call": "POST /bean/read", "body": {...}}             a call; "expect": 200 stops the run on another status
  {"wait": "bean_wifi_done", "timeout": 300}             the device log's events until one of that kind (a prefix
                                                          too: "bean_wifi_"), each event a line; "match": {"why": ...}
                                                          its data must have those values too
  {"sleep": 5}
What it does is not put back after: a stop of the recording (POST /bean/record {"on": false}) also keeps the app from
starting it again on the next connect (auto_start false) until the interface closes; /flags {"auto_start": true} or
POST /bean/record {"on": true} to have it record again.
A fast transfer (POST /bean/wifi {"on": true}) that stalls opens a new hotspot again and again (up to `reopens`, 8):
to stop that loop, POST /flags {"reopens": 0} first. A debug read (/bean/read) opens none again.
POST /flags {"max_kbps": 300} paces Wi-Fi reads to about 300 KB/s (0: as fast as they come); {"reasks": 2} has a
debug read that stalls over Wi-Fi ask again on the same socket, from the next unit, up to twice before it ends.
{"reconnect_s": 3} (0-60, 3 by default, 0: off) has any Wi-Fi read, a fast transfer too, with no new unit for 3 s
(units sent again do not count; 8 s at least while it waits for an ask's first unit; none once read to the end)
close its socket and open a new one on the same hotspot, from the next unit, up to "reconnects" (0-20, 3) times a
hotspot; it must be below stall_s, which comes first otherwise.
Each new socket logs bean_wifi_reconnect, its first new unit bean_wifi_resumed. A new socket takes up to about 5 s on
iOS, about 15 s on Android (TCP, TLS and the WebSocket handshake 5 s each). With "read_gap_ms" 3000 or more, a very
low "max_kbps" (about 1), or "stall_s" 8 or less, set {"reconnect_s": 0} first: a read going as it should would get
new sockets too. {"ecn": false} / {"ack_stretch": false}: iOS only (400 on Android), the bean's TCP without ECN or
without stretched ACKs, from its next socket. {"frame_log": true} keeps the latest 5000 WebSocket frames:
`call GET /bean/frames > frames.json` takes them, {frames, dropped}. On iOS pings and pongs show only with
{"pong": "manual"} set before the socket opens (the app answers them itself then; Network.framework takes them
otherwise and the app never sees them).
The frames (and "dropped") are emptied when frame_log turns on and when each /bean/read begins: take them before the
next read. {"keep_files": true}: the app deletes nothing off the bean by itself, not even the files the server has
whole, so one file can be read again and again; each file it leaves is logged once (bean_delete). POST /bean/delete
still deletes. Off again (or the interface closed), the next check deletes as before.
{"wire_log": true} (iOS and Android, one format): `call GET /bean/wire > wire.json` takes {platform, events,
dropped}, the latest 20000 events: each WebSocket frame (t frame: dir, op, fin, masked, len, head = its first 32
bytes as hex), the TLS each socket asked for and agreed on (t tls: min, max, ciphers, alpn, version, cipher as an IANA
code such as c030, alpn_got), the TCP every 100 ms (t tcp: win_ms; rx_app, the bytes the app read, on both; rx_stack,
what Network.framework handed up (iOS); rx_tcp, rx_dup, rx_ooo, retx, srtt_ms, rcv_avail (iOS); rcvbuf (Android);
udp_ok, udp_fail: the keep-alive's sends so far). null: what that platform does not give (iOS: a message, not its
frames, so no fin or mask, unless ws_impl nw; no SO_RCVBUF. Android: no RTT, retransmits or window). Full, the oldest 2000 go at once.
Emptied when wire_log turns on and when each /bean/read begins: take it before the next read. Turn it on before the
socket opens (the TCP's sampling starts with the socket).
{"read_gap_ms": 50} (both): the next socket read at least 50 ms after the one before, after data messages only (with
max_kbps: the longer).
iOS only (400 on Android), each from the next socket: {"nodelay": true}; {"tls_min"/"tls_max": "1.2"} (default,
1.2, 1.3); {"tls_ciphers": ["c030", ...]} (IANA codes offered in that order; [] iOS's own); {"alpn": "http/1.1"}
(default: none added); {"udp_keepalive_ms": 100} (UDP to the bean's port 32003 from the join, from an unconnected
socket as Android sends every 100 ms; 0 none, as by default; its sends counted in the wire log and the stall's log);
{"ping_ms": 1000} (a WebSocket ping from the phone; 0 none); {"pong": "manual"}. tls_min may not be above tls_max.
{"tls_max": "1.2"} has the ClientHello carry no post-quantum group and no GREASE (inferred from BoringSSL; a capture
says for sure); what is agreed does not change, both phones agree on 1.2 / c030 anyway. Setting the groups alone takes
a private API: not done.
{"ws_impl": "nw"} (iOS only): the WebSocket done by the app over Network.framework's TLS and TCP, as Android does it
(the same handshake headers; pings answered by the app whatever pong says); each frame both ways in the wire log with
its FIN and mask. Then only: {"read_chunk": 4096} (the most bytes a socket read takes, 1-1048576; 65536);
{"mask": "00000000"} (each frame from the phone masked with that key, 8 hex digits; "random", as by default: a new key
each frame); {"frame_max": 8} (a message from the phone split into frames of at most 8 bytes, 0-65536; 0: one frame,
as Android). These three act at each read or send, as they are then; ws_impl from the next socket. Each message is
paced (read_gap_ms, max_kbps) on its own, as without nw. The bean's close or a bad frame: a close frame back, the
socket ended. The receive buffer (rcvbuf) is not a knob: NWConnection has no such option, nw or not.
Each socket's knobs, and the TLS version and suite agreed, are in its bean_wifi_socket event.
The token: --token or APPDEBUG_TOKEN. Who calls (the device log's caller): --caller, else "appdebug".
"""
import argparse
import http.client
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

PHONE_PORT = 8724


def out(o):
    print(json.dumps(o, ensure_ascii=False), flush=True)


class Phone:
    def __init__(self, port, token, caller):
        self.base, self.token, self.caller = f"http://127.0.0.1:{port}", token, caller

    def call(self, method, path, body=None, timeout=30):
        data = None if body is None else json.dumps(body).encode()
        q = urllib.request.Request(self.base + path, data=data, method=method,
                                   headers={"Authorization": f"Bearer {self.token}", "X-Debug-Caller": self.caller,
                                            "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(q, timeout=timeout) as r:
                return r.status, json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"null")
        except (urllib.error.URLError, OSError) as e:  # not there (the interface off, no forward) or no answer in time
            raise SystemExit(f"{method} {path}: {getattr(e, 'reason', e)}")

    def events(self, after, kinds=None):
        q = f"/events?poll=1&after={after}" + (f"&kinds={kinds}" if kinds else "")
        status, got = self.call("GET", q)
        if status != 200:
            raise SystemExit(f"events: {status} {got}")
        return got["next"], got["events"]

    def wait(self, kind, timeout, after, kinds=None, match=None):
        """Prints each event until one of `kind` (a prefix) with `match` in its data: that one, or None at the timeout.
        One event stream (SSE) for it, so one call in the device log however long it waits."""
        end = time.monotonic() + timeout
        q = urllib.request.Request(self.base + f"/events?after={after}" + (f"&kinds={kinds}" if kinds else ""),
                                   headers={"Authorization": f"Bearer {self.token}", "X-Debug-Caller": self.caller})
        try:
            r = urllib.request.urlopen(q, timeout=5)  # the phone sends a ping each second or so while there is nothing
        except urllib.error.HTTPError as e:
            raise SystemExit(f"events: {e.code} {e.read().decode(errors='replace')}")
        except (urllib.error.URLError, OSError) as e:
            raise SystemExit(f"events: {getattr(e, 'reason', e)}")
        with r:
            while time.monotonic() < end:
                try:
                    line = r.readline()  # TimeoutError: not even a ping for 5 s
                except (OSError, http.client.HTTPException) as e:
                    raise SystemExit(f"events: the stream ended (the interface closed?): {e!r}")
                if not line:
                    raise SystemExit("events: the stream ended (the interface closed?)")
                if not line.startswith(b"data: "):
                    continue
                e = json.loads(line[6:])
                after = max(after, e.get("n", after))
                out({"event": e})
                d = e.get("data") or {}
                if str(d.get("kind", "")).startswith(kind) and all(d.get(k) == v for k, v in (match or {}).items()):
                    return e, after
        return None, after


def forward(args):
    """The phone's port on this Mac's `args.port`: the process to stop after (iproxy), or None."""
    if args.android:
        subprocess.run(["adb"] + (["-s", args.serial] if args.serial else []) +
                       ["forward", f"tcp:{args.port}", f"tcp:{PHONE_PORT}"], check=True, stdout=subprocess.DEVNULL)
        return None
    if args.ios:
        p = subprocess.Popen(["iproxy", f"{args.port}:{PHONE_PORT}"] + (["-u", args.serial] if args.serial else []),
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(50):  # listening within 5 s
            try:
                socket.create_connection(("127.0.0.1", args.port), timeout=0.2).close()
                return p
            except OSError:
                time.sleep(0.1)
        p.terminate()
        raise SystemExit("iproxy did not listen: is the iPhone on USB (idevice_id -l)?")
    return None


def run(phone, steps):
    after, _ = phone.events(0)  # what came before the run is not waited for
    for i, s in enumerate(steps):
        if "call" in s:
            method, path = s["call"].split(" ", 1)
            status, got = phone.call(method, path, s.get("body"))
            out({"step": i, "call": s["call"], "status": status, "result": got})
            if "expect" in s and status != s["expect"]:
                return 1
        elif "wait" in s:
            e, after = phone.wait(s["wait"], s.get("timeout", 120), after, s.get("kinds"), s.get("match"))
            out({"step": i, "wait": s["wait"], "got": e is not None})
            if e is None and s.get("required", True):
                return 1
        elif "sleep" in s:
            time.sleep(s["sleep"])
            out({"step": i, "slept": s["sleep"]})
        else:
            raise SystemExit(f"step {i}: call, wait or sleep")
    return 0


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    where = a.add_mutually_exclusive_group()
    where.add_argument("--android", action="store_true", help="adb forward first")
    where.add_argument("--ios", action="store_true", help="iproxy while this runs")
    a.add_argument("--serial", help="adb serial or the iPhone's UDID")
    a.add_argument("--port", type=int, default=PHONE_PORT, help="this Mac's port")
    a.add_argument("--token", default=os.environ.get("APPDEBUG_TOKEN"))
    a.add_argument("--caller", default="appdebug")
    sub = a.add_subparsers(dest="cmd", required=True)
    sub.add_parser("state")
    c = sub.add_parser("call")
    c.add_argument("method"); c.add_argument("path"); c.add_argument("body", nargs="?")
    e = sub.add_parser("events")
    e.add_argument("--after", type=int, default=0); e.add_argument("--kinds")
    e.add_argument("--until", default=""); e.add_argument("--timeout", type=float, default=60)
    r = sub.add_parser("run")
    r.add_argument("scenario")
    args = a.parse_args()
    if not args.token:
        raise SystemExit("the token the phone shows: --token or APPDEBUG_TOKEN")
    proxy = forward(args)
    try:
        phone = Phone(args.port, args.token, args.caller)
        if args.cmd == "state":
            status, got = phone.call("GET", "/state")
            out({"status": status, "result": got})
            return 0 if status == 200 else 1
        if args.cmd == "call":
            status, got = phone.call(args.method.upper(), args.path, json.loads(args.body) if args.body else None)
            out({"status": status, "result": got})
            return 0 if status == 200 else 1
        if args.cmd == "events":
            if args.until:
                return 0 if phone.wait(args.until, args.timeout, args.after, args.kinds)[0] else 1
            for ev in phone.events(args.after, args.kinds)[1]:
                out({"event": ev})
            return 0
        with open(args.scenario) as f:
            return run(phone, json.load(f))
    finally:
        if proxy:
            proxy.terminate()


if __name__ == "__main__":
    sys.exit(main())
