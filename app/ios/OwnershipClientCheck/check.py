"""From app/ run python3 ios/OwnershipClientCheck/check.py on a macOS host."""

from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import TCPServer
import subprocess
import tempfile
import threading


asked = []  # by the app: every request of its carries the account's token


class Peer(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.headers["Authorization"]:
            asked.append(self.path)
        self.send_error(404)

    do_POST = do_GET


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
    exe, link, radio = Path(tmp) / "client", Path(tmp) / "link", Path(tmp) / "libRadio.a"
    runner = [f"ios/Runner/{f}.swift" for f in ("TenantCertAuth", "Ownership")] + ["ios/CertCheck/FakeBoard.swift"]
    builds = [subprocess.Popen(["swiftc", "-o", exe, *runner, "ios/OwnershipClientCheck/main.swift"])]
    # BleLinkCheck: Ble.swift itself, with a radio in memory in CoreBluetooth's place
    subprocess.run(["swiftc", "-emit-library", "-static", "-emit-module", "-module-name", "CoreBluetooth", "-emit-module-path",
                    Path(tmp) / "CoreBluetooth.swiftmodule", "-o", radio, "ios/BleLinkCheck/CoreBluetooth.swift"], check=True)
    builds.append(subprocess.Popen(["swiftc", "-I", tmp, "-o", link, *runner, radio, "ios/BleLinkCheck/main.swift",
                                    *(f"ios/Runner/{f}.swift" for f in ("Ble", "Store", "DeviceLog", "Dfu", "SmpDfu"))]))
    assert [b.wait() for b in builds] == [0, 0]
    scenarios = "refused", "stale", "lost", "accepted", "plain", "stripped", "unbind", "find"
    for s in scenarios:
        (Path(tmp) / s).mkdir()
    links = {s: subprocess.Popen([link, s], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, cwd=(Path(tmp) / s))
             for s in scenarios}
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        # older recorders and the D3200 go on whatever the server is: the client is given one, and asks it nothing
        subprocess.run([exe, f"http://127.0.0.1:{server.server_address[1]}"], check=True, timeout=30)
        assert not asked, asked
        for scenario, run in links.items():
            said = run.communicate(timeout=30)[0]
            assert run.returncode == 0, (scenario, said[-2000:])
    finally:
        server.shutdown()
        worker.join()
print("ownership client and BLE link checks passed")
