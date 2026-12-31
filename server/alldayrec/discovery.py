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


def interfaces(host):
    rows = addresses.pick(addresses.interfaces(), host)
    return [r["ip"] for r in rows if r["kind"] == "lan"]


async def advertise(server_id: str, host: str, port: int):
    try:
        from zeroconf import ServiceInfo, Zeroconf
    except ImportError:
        log.warning("mDNS unavailable; use the QR code or enter the address manually")
        return

    # Create and close the responder off the ASGI event loop. Each operation
    # finishes before the next one starts, including during server shutdown.
    limiter = anyio.CapacityLimiter(1)

    async def call(fn, *args):
        return await anyio.to_thread.run_sync(fn, *args, limiter=limiter)

    label = name(server_id)
    while True:
        try:
            ips = await call(interfaces, host)
            if not ips:
                await anyio.sleep(30)
                continue
            info = ServiceInfo(SERVICE, f"{label}.{SERVICE}", port=port, server=f"{label}.local.",
                               properties={"v": "1", "server_id": server_id, "name": label}, parsed_addresses=ips)
            dns = await call(Zeroconf, ips)
            try:
                await call(dns.register_service, info)
                while True:
                    await anyio.sleep(30)
                    if await call(interfaces, host) != ips:
                        break
            finally:
                with anyio.CancelScope(shield=True):
                    await call(dns.close)
        except OSError:
            log.warning("mDNS network unavailable; retrying in 30 seconds")
        except Exception:
            log.exception("mDNS registration failed; retrying in 30 seconds")
        else:
            continue  # Interfaces changed, re-register immediately.
        await anyio.sleep(30)
