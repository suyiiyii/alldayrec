"""From app/ run python3 ios/OwnershipClientCheck/check.py on a macOS host."""

from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import TCPServer
import subprocess
import tempfile
import threading


unexpected_requests = []


class RejectAllPeer(BaseHTTPRequestHandler):
    """Any HTTP hit from offline D3200 / legacy LR / cached-v2 tests is a failure."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.startswith("/api/"):
            unexpected_requests.append(("GET", self.path))
        self.send_response(500)
        self.end_headers()

    def do_POST(self):
        if self.path.startswith("/api/"):
            unexpected_requests.append(("POST", self.path))
        self.send_response(500)
        self.end_headers()


class Local(HTTPServer):
    server_bind = TCPServer.server_bind  # HTTPServer's looks its own name up first: up to 35 s on some networks


# StoreCheck exercises the discovery decision. Check the actual CoreBluetooth dispatch site too.
ble = Path("ios/Runner/Ble.swift").read_text()
ownership = Path("ios/Runner/Ownership.swift").read_text()
recorder = Path("ios/Runner/Recorder.swift").read_text()
restore = ble.split("case .reconnectOriginal(let id):")[1].split("case .candidate")[0]
assert "authorize(p)" in restore and "connect(p," not in restore
# Nothing of a recorder is read, paired with or subscribed to before its AUTH exchange and the commit.
session = ble.split("private func session(")[1].split("private func sync(")[0]
gate = session.index("try access.discover("), session.index("if access.managed {"), session.index("prove(p, access)")
business = [session.index(s) for s in ("read(p, Ble.store, Ble.time", "try access.select()", "subscribe(p, Ble.ctrl)",
                                       "subscribe(p, Ble.data)", "subscribe(p, Ble.live)", "sync(p)", "status(p, name")]
assert list(gate) == sorted(gate) and gate[-1] < min(business)
assert session.index("} else {\n        // the first encrypted read") < min(business)
# v1 ownership/lease endpoints and MethodChannel handlers must stay completely removed.
for banned in ("RecorderAuth", "RecorderAccess", "issuer_key", '"lease"', '"renew"', '"grant"', '"query"', '"claim"', '"release"', "clearSelection", "struct Selection"):
    assert banned not in ownership, f"stale v1/dead symbol in Ownership.swift: {banned}"
for banned in ('"verifySource"', '"release"', "clearSelection"):
    assert banned not in recorder, f"stale v1/dead symbol in Recorder.swift: {banned}"
assert "Ble.isClearConfirmed(" in ble, "forgetAll must verify clear with Ble.isClearConfirmed"
assert not Path("ios/Runner/RecorderAuth.swift").exists()
assert not Path("ios/OwnershipCheck").exists()

SCENARIOS = (
    "refused", "stale", "lost", "accepted", "uncached", "bind_refused", "bind_uncached",
    "legacy_offline", "find_unbound", "find_unbound_legacy", "find_bound_denied",
    "find_retry_and_bind", "find_stale_state", "clear_confirm",
    "find_stop_then_bind", "find_teardown_timeout_retry", "find_late_connect_during_disconnecting",
)

with tempfile.TemporaryDirectory() as tmp, Local(("127.0.0.1", 0), RejectAllPeer) as server:
    exe, link, radio = Path(tmp) / "client", Path(tmp) / "link", Path(tmp) / "libRadio.a"
    runner = [f"ios/Runner/{f}.swift" for f in ("TenantCertAuth", "Ownership")] + ["ios/CertCheck/FakeBoard.swift"]
    builds = [subprocess.Popen(["swiftc", "-o", exe, *runner, "ios/OwnershipClientCheck/main.swift"])]
    # BleLinkCheck: Ble.swift itself, with a radio in memory in CoreBluetooth's place
    subprocess.run(["swiftc", "-emit-library", "-static", "-emit-module", "-module-name", "CoreBluetooth", "-emit-module-path",
                    Path(tmp) / "CoreBluetooth.swiftmodule", "-o", radio, "ios/BleLinkCheck/CoreBluetooth.swift"], check=True)
    builds.append(subprocess.Popen(["swiftc", "-I", tmp, "-o", link, *runner, radio, "ios/BleLinkCheck/main.swift",
                                    *(f"ios/Runner/{f}.swift" for f in ("Ble", "Store", "DeviceLog", "Dfu", "SmpDfu"))]))
    assert [b.wait() for b in builds] == [0, 0]
    links = {s: subprocess.Popen([link, s], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
             for s in SCENARIOS}
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        subprocess.run([exe, f"http://127.0.0.1:{server.server_address[1]}"], check=True, timeout=30)
        assert not unexpected_requests, f"offline paths hit server: {unexpected_requests}"
        for scenario, run in links.items():
            said = run.communicate(timeout=30)[0]
            assert run.returncode == 0, (scenario, said[-2000:])
    finally:
        server.shutdown()
        worker.join()
print(f"ownership client and {len(SCENARIOS)} BLE link checks passed")
