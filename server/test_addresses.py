"""The phone address picker uses local IPv4 interfaces, even with no networking tools on PATH."""
import socket
from types import SimpleNamespace

from alldayrec import addresses
from alldayrec.addresses import pick, proxied, tag


def test_native_enumeration_without_tools(monkeypatch):
    monkeypatch.setenv("PATH", "")
    ifaces = addresses.interfaces()
    assert ifaces  # at least loopback, even on an isolated runner
    for name, ip in ifaces:
        assert name and socket.inet_pton(socket.AF_INET, ip)


def test_interfaces(monkeypatch):
    monkeypatch.setenv("PATH", "")
    lan = str(addresses.LAN[0][7])
    tail = str(addresses.TAILSCALE[9])
    public = str(addresses.LAN[2].broadcast_address + 1)

    def ipv4(ip):
        return SimpleNamespace(family=socket.AF_INET, address=ip)

    adapters = {
        "lo": [ipv4("127.0.0.1"), ipv4(str(addresses.LAN[0][2]))],
        "lo:1": [ipv4(str(addresses.LAN[0][5]))],
        "lo0": [ipv4(str(addresses.LAN[0][3]))],
        "Ethernet": [ipv4(str(addresses.LAN[0][4]))],
        "Wi-Fi": [SimpleNamespace(family=socket.AF_INET6, address="::1"), ipv4(lan)],
        "en0": [ipv4(lan), ipv4(public)],
        "utun4": [ipv4(tail)],
    }
    for name in ("docker0", "br-test", "bridge0", "vEthernet (WSL)", "vEthernet (Default Switch)"):
        adapters[name] = [ipv4(str(addresses.LAN[1][2]))]
    monkeypatch.setattr(addresses.psutil, "net_if_addrs", lambda: adapters)
    monkeypatch.setattr(addresses.psutil, "net_if_stats", lambda: {"Ethernet": SimpleNamespace(isup=False)})
    ifaces = addresses.interfaces()
    assert pick(ifaces, "") == [{"ip": tail, "kind": "tailscale"}, {"ip": lan, "kind": "lan"},
                                {"ip": public, "kind": "public"}]
    assert pick(ifaces, "127.0.0.1") == []
    assert pick(ifaces, tail) == [{"ip": tail, "kind": "tailscale"}]


def test_adapter_errors(monkeypatch):
    def failed():
        raise OSError

    monkeypatch.setattr(addresses.psutil, "net_if_stats", failed)
    monkeypatch.setattr(addresses.psutil, "net_if_addrs", lambda: {"lo": [SimpleNamespace(family=socket.AF_INET, address="127.0.0.1")]})
    assert addresses.interfaces() == [("lo", "127.0.0.1")]
    monkeypatch.setattr(addresses.psutil, "net_if_addrs", failed)
    assert addresses.interfaces() == []


def test_tag():
    assert [tag(x) for x in ("100.80.0.1", "100.127.255.254", "100.128.0.1", "172.16.0.1", "172.31.9.9", "172.32.0.1",
                             "169.254.1.1", "127.0.0.1", "8.8.8.8")] == \
        ["tailscale", "tailscale", "public", "lan", "lan", "public", None, None, "public"]


def test_proxied():
    assert not proxied("127.0.0.1:8770", False, 8770)
    assert not proxied("[::1]:8770", False, 8770)
    assert proxied("rec.example.com", False, 8770), "no port: 80 or 443 in front of the listener"
    assert proxied("192.168.1.20:8770", True, 8770), "X-Forwarded-* says so"
    assert proxied("192.168.1.20:9000", False, 8770), "a port forward (Docker's 9000:8770)"
