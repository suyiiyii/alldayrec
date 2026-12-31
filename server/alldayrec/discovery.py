"""Advertise a pseudonymous instance only on the private interfaces it listens on."""
import ipaddress
import logging
import re
import secrets

import anyio

from alldayrec import addresses, tenant

SERVICE = "_alldayrec._tcp.local."
TAIL_V6 = ipaddress.ip_network("fd7a:115c:a1e0::/48")
ULA = ipaddress.ip_network("fc00::/7")
log = logging.getLogger("live")


def private(ip: str) -> bool:
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    if isinstance(addr, ipaddress.IPv6Address):
        if addr.ipv4_mapped is None:
            return addr.is_loopback or addr in TAIL_V6 or addr in ULA or addr.is_link_local
        addr = addr.ipv4_mapped
    return addr.is_loopback or addr.is_link_local or addr in addresses.TAILSCALE or any(addr in network for network in addresses.LAN)


def identity() -> str:
    path = tenant.DATA_DIR / "server_id"
    if not path.exists():
        try:
            with path.open("x") as f:
                f.write(secrets.token_hex(16))
        except FileExistsError:
            pass
    value = path.read_text().strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{16,64}", value):
        raise ValueError("invalid server_id")
    return value


def name(server_id: str) -> str:
    return "AllDayRec-" + server_id[:8]


async def interfaces(host):
    rows = addresses.pick(await anyio.to_thread.run_sync(addresses.interfaces), host)
    return [r["ip"] for r in rows if private(r["ip"])]


async def advertise(server_id: str, host: str, port: int):
    try:
        from zeroconf import ServiceInfo
        from zeroconf.asyncio import AsyncZeroconf

        label = name(server_id)
        ips = await interfaces(host)
        while True:
            if not ips:
                await anyio.sleep(30)
                ips = await interfaces(host)
                continue
            info = ServiceInfo(SERVICE, f"{label}.{SERVICE}", port=port, server=f"{label}.local.",
                               properties={"v": "1", "server_id": server_id, "name": label}, parsed_addresses=ips)
            dns = AsyncZeroconf(interfaces=ips)
            try:
                await dns.async_register_service(info)
                while True:
                    await anyio.sleep(30)
                    current = await interfaces(host)
                    if current != ips:
                        ips = current
                        break
            finally:
                with anyio.move_on_after(3, shield=True):
                    await dns.async_close()
    except Exception:
        log.warning("mDNS unavailable; use the QR code or enter the address manually")
