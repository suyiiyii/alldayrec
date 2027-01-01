"""From app/ run python3 ios/OwnershipClientCheck/check.py on a macOS host."""

import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import TCPServer
import subprocess
import tempfile
import threading


events = []
requests = {}
versions = []
EXPECTED = [
    ("connect", "ok"), ("connect", "close"), ("connect", "ok"), ("connect", "close"),
    ("connect", "cancelled"),
    ("connect", "ok"), ("renew", "cancelled"), ("connect", "close"),
    ("connect", "ok"), ("board_clear", "uncertain"), ("connect", "close"),
    ("release", "ok"),
]


class Peer(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        assert self.path == "/api/client-config"
        self.reply(dict(recorder_ownership=dict(
            instance_id="i", tenant_uid="t", subject_id="s", credential_id=None,
            permissions=["use", "manage"], protocol_versions=versions, ownership_version=1)))

    def do_POST(self):
        q = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        path = self.path.split("/")[-1]
        op, req = q.get("action", path), q["request_id"]
        record = dict(family=q["family"], device_ref="d" + q["family"], device_name=q["device_name"],
                      hardware_id=None, identity_level="legacy", shared_scope="private",
                      owner_subject={k: q[k] for k in ("instance_id", "tenant_uid", "subject_id")},
                      owner_epoch=1, min_protocol=0)
        r = dict(ownership_version=1, request_id=req, action=op, reason=None, decision="ok")
        if path in ("commit", "close"):
            assert requests[req] == (q["session_id"], q["lease_id"], op)
            outcome = q.get("outcome", "close")
            events.append((op, outcome))
            if outcome == "uncertain":
                r.update(decision=outcome, reason="verify_required", state="unknown", record=None)
            elif outcome == "cancelled":
                r.update(decision=outcome)
            elif outcome == "ok":
                if op == "release":
                    record.update(owner_epoch=2, owner_subject=None)
                r.update(decision="committed", state="unowned" if op == "release" else "owned_by_me", record=record)
        elif path == "query":
            r.update(state="owned_by_me", record=record)
        else:
            requests[req] = (q["session_id"], req, op)
            r.update(**record, server_time=1893456000, expires_at=1893456300, lease_id=req, decision="permitted")
        self.reply(r)


class Local(HTTPServer):
    server_bind = TCPServer.server_bind  # HTTPServer's looks its own name up first: up to 35 s on some networks


# StoreCheck exercises the discovery decision. Check the actual CoreBluetooth dispatch site too.
ble = Path("ios/Runner/Ble.swift").read_text()
restore = ble.split("case .reconnectOriginal(let id):")[1].split("case .candidate")[0]
assert "authorize(p)" in restore and "connect(p," not in restore
# Nothing of a recorder is read, paired with or subscribed to before its AUTH exchange and the commit.
session = ble.split("private func session(")[1].split("private func sync(")[0]
gate = session.index("try access.discover("), session.index("if access.managed {"), session.index("prove(p, access)")
business = [session.index(s) for s in ("read(p, Ble.store, Ble.time", "try access.select()", "subscribe(p, Ble.ctrl)",
                                       "subscribe(p, Ble.data)", "subscribe(p, Ble.live)", "sync(p)", "status(p, name")]
assert list(gate) == sorted(gate) and gate[-1] < min(business)
assert session.index("} else {\n        // the first encrypted read") < min(business)
with tempfile.TemporaryDirectory() as tmp, Local(("127.0.0.1", 0), Peer) as server:
    exe = Path(tmp) / "client"
    subprocess.run(["swiftc", "-o", exe, "ios/Runner/RecorderAuth.swift", "ios/Runner/TenantCertAuth.swift",
                    "ios/Runner/Ownership.swift", "ios/CertCheck/FakeBoard.swift", "ios/OwnershipClientCheck/main.swift"], check=True)
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        for versions in [], [2], [1, 2]:  # old recorders and the D3200 go on alike whatever the server can sign for new ones
            events.clear()
            requests.clear()
            subprocess.run([exe, f"http://127.0.0.1:{server.server_address[1]}"], check=True, timeout=30)
            assert events == EXPECTED, (versions, events)
    finally:
        server.shutdown()
        worker.join()
print("ownership client check passed")
