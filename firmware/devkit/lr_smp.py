"""Updates of a board with MCUboot (lr.sh build r2c-mcuboot) over Bluetooth, MCUmgr's SMP: the bench's tool.
    uv run --no-project --with bleak python lr_smp.py CMD --name LR-R2C-XXXX     the full name: never "the nearest one"
      state                what is in the two slots
      upload FILE          into the second slot; goes on where a cut upload stopped
      test FILE            start that image, in the second slot already, once at the next reset
      confirm              keep the running image (it does so itself after ~10 s of running well)
      reset                restart; an image not confirmed by then is swapped back
      ota FILE             all of it: upload, test, reset, then wait for the new image to confirm itself
    python3 lr_smp.py info FILE                                                  no Bluetooth: the image's header and hash
    python3 lr_smp.py pack app_update.bin --config .config -o OUT.zip            the package (lr.sh pkg r2c-mcuboot)
    python3 lr_smp.py --selftest [app_update.bin]
FILE: app_update.bin or the package. The link must be encrypted: the computer pairs at the first command.
"""
import argparse
import asyncio
import hashlib
import json
import re
import struct
import sys
import time
import uuid
import zipfile
from pathlib import Path

import lr_auth

CHAR = str(uuid.UUID("da2e7828fbce4e01ae9e261174997c48"))  # SMP's one characteristic
READ, WRITE = 0, 2
OS, IMG = 0, 1  # groups
RESET, PARAMS = 5, 6  # OS commands
STATE, UPLOAD = 0, 1  # IMG commands
BUF, MAX_FRAME = 512, 4096  # the board's request buffer (r2c_mcuboot.conf); an answer
SLOT = 0x82000 - 0xC000  # pm_static_r2c_mcuboot.yml
# sha256 of the public half of MCUboot's root-ec-p256.pem, what lr.sh signs with when LR_MCUBOOT_KEY is not set
DEV_KEY = "e30466f6b8470c1f29070b17f1e2d3e94d445e3f608087fdc711e4382bb538b6"


class SmpError(Exception):
    pass


# ---- CBOR: what SMP uses of it -----------------------------------------------------------------------------------

def _head(major: int, n: int) -> bytes:
    if n < 24:
        return bytes([major << 5 | n])
    for i, size in enumerate((1, 2, 4, 8)):
        if n < 1 << 8 * size:
            return bytes([major << 5 | 24 + i]) + n.to_bytes(size, "big")
    raise ValueError(n)


def cbor(v) -> bytes:
    if v is None or isinstance(v, bool):
        return {False: b"\xf4", True: b"\xf5", None: b"\xf6"}[v]
    if isinstance(v, int):
        return _head(0, v) if v >= 0 else _head(1, -1 - v)
    if isinstance(v, bytes):
        return _head(2, len(v)) + v
    if isinstance(v, str):
        return _head(3, len(v.encode())) + v.encode()
    if isinstance(v, list):
        return _head(4, len(v)) + b"".join(map(cbor, v))
    if isinstance(v, dict):  # by the encoded keys, RFC 8949 4.2.1
        return _head(5, len(v)) + b"".join(k + x for k, x in sorted((cbor(k), cbor(x)) for k, x in v.items()))
    raise TypeError(type(v))


_BREAK = object()


def uncbor(b: bytes):
    """The one value b holds. Maps and lists come from Zephyr with no length, closed by 0xff."""
    def item(i):
        major, info = b[i] >> 5, b[i] & 31
        i += 1
        if major == 7:
            if info == 31:
                return _BREAK, i
            if info in (20, 21, 22, 23):  # 23: undefined
                return {20: False, 21: True}.get(info), i
            raise ValueError(f"CBOR simple value {info}")
        n = info
        if 24 <= info <= 27:
            size = 1 << info - 24
            n = int.from_bytes(take(i, size), "big")
            i += size
        elif info > 27 and not (info == 31 and major in (4, 5)):
            raise ValueError("CBOR length")
        if major == 0:
            return n, i
        if major == 1:
            return -1 - n, i
        if major in (2, 3):
            s = take(i, n)
            return s if major == 2 else s.decode(), i + n
        if major not in (4, 5):
            raise ValueError(f"CBOR type {major}")
        out = []
        while info == 31 or len(out) < n * (major - 3):
            v, i = item(i)
            if v is _BREAK:
                if info != 31:
                    raise ValueError("CBOR break")
                break
            out.append(v)
        if major == 4:
            return out, i
        if len(out) % 2:
            raise ValueError("CBOR map")
        return dict(zip(out[::2], out[1::2])), i

    def take(i, n):
        if i + n > len(b):
            raise ValueError("CBOR cut short")
        return b[i:i + n]

    try:
        v, end = item(0)
    except IndexError:
        raise ValueError("CBOR cut short") from None
    if v is _BREAK or end != len(b):
        raise ValueError("CBOR trailing bytes")
    return v


# ---- SMP ---------------------------------------------------------------------------------------------------------

def frame(op: int, group: int, cmd: int, seq: int, body: dict) -> bytes:
    b = cbor(body)
    return struct.pack(">BBHHBB", 1 << 3 | op, 0, len(b), group, seq, cmd) + b  # 1 << 3: SMP version 2


class Smp:
    """Requests and answers (docs/PROTOCOLS.md 10.2) over send(bytes), at most max_write a call; feed() takes the
    notifications, in pieces as they come."""

    def __init__(self, send, max_write: int, timeout: float = 10):
        self.send, self.max_write, self.timeout = send, max_write, timeout
        self.seq, self.rx, self.got, self.gap = 0, b"", asyncio.Queue(), 0.005

    def feed(self, b: bytes):
        self.rx += bytes(b)
        if len(self.rx) < 8:
            return
        n = 8 + int.from_bytes(self.rx[2:4], "big")
        if n > MAX_FRAME or len(self.rx) > n:
            self.rx = b""
            self.got.put_nowait(None)  # a bad frame
        elif len(self.rx) == n:
            self.got.put_nowait(self.rx)
            self.rx = b""

    async def write(self, b: bytes):
        for i in range(0, len(b), self.max_write):
            if i:
                await asyncio.sleep(self.gap)  # bleak does not wait for room in the system's queue
            await self.send(b[i:i + self.max_write])

    async def ask(self, op: int, group: int, cmd: int, body: dict, tries: int = 1, wait: float = 1) -> dict:
        """tries > 1 only for what may safely arrive twice; wait: times the timeout"""
        why = "no answer from the board"
        for n in range(tries):
            if n:
                # Zephyr keeps a request cut short, over a lost link too, and adds ours to it: overrun it, and it is
                # dropped. 0xfe: as a header of its own a length the board turns down
                # (the shorter piece first: whole ones would fill a lost one's place exactly, and it would count)
                await self.write(b"\xfe" * (self.max_write - 1))
                await self.write(b"\xfe" * BUF)
            self.seq, self.rx = (self.seq + 1) % 256, b""
            while not self.got.empty():
                self.got.get_nowait()
            await self.write(frame(op, group, cmd, self.seq, body))
            end = time.monotonic() + self.timeout * wait
            while (left := end - time.monotonic()) > 0:
                try:
                    a = await asyncio.wait_for(self.got.get(), left)
                except asyncio.TimeoutError:
                    break
                if a is None:
                    why = "bad_frame: an answer longer than it says, or than 4096 B"
                    break
                if (a[0] & 7, a[4:6], a[6], a[7]) != (op + 1, group.to_bytes(2, "big"), self.seq, cmd):
                    continue  # a late answer to an earlier try
                v = uncbor(a[8:])
                if not isinstance(v, dict):
                    raise SmpError("the answer is not a map")
                if err := v.get("err"):
                    raise SmpError(f"the board refused: group {err.get('group')} error {err.get('rc')}")
                if v.get("rc"):
                    raise SmpError(f"the board refused: error {v['rc']}")
                return v
        raise SmpError(why)

    async def images(self) -> list:
        return (await self.ask(READ, IMG, STATE, {}, 3))["images"]

    async def upload(self, data: bytes, progress=lambda off: None):
        try:
            room = min((await self.ask(READ, OS, PARAMS, {}, 3)).get("buf_size", 384), BUF)
        except SmpError:
            room = 384  # Zephyr's default
        off = back = 0
        first = {"image": 0, "len": len(data), "off": 0, "sha": hashlib.sha256(data).digest()}
        while off < len(data):
            body = first if off == 0 else {"off": off}
            # 8 header, 8 for "data"'s key and length; the flash takes whole words, so all but the last piece are 8-aligned
            n = (room - 16 - len(cbor(body))) // 8 * 8
            if n < (8 if off else 32):  # the first piece: all of the image's header
                raise SmpError(f"the board's buffer of {room} B is too little")
            # the first piece may erase the slot
            v = await self.ask(WRITE, IMG, UPLOAD, {**body, "data": data[off:off + n]}, 3, 1 if off else 2)
            if v.get("match") is False:
                raise SmpError("the board's check of the image failed (match: false); not started")
            new = v.get("off")
            if not isinstance(new, int) or not 0 <= new <= len(data):
                raise SmpError(f"the board's offset is {new}")
            back += new <= off
            if back > 5:
                raise SmpError(f"the board keeps going back, now from {off} to {new} of {len(data)} B")
            off = new  # the board's word: a resumed upload jumps ahead, a lost piece goes back
            progress(off)


# ---- the image ---------------------------------------------------------------------------------------------------

def image_info(b: bytes) -> dict:
    """An MCUboot image's header and TLVs, its hash checked. ValueError: not one, cut short or changed."""
    if len(b) < 32:
        raise ValueError("too short for an image")
    magic, _, hdr, prot, size, flags, major, minor, rev, build = struct.unpack_from("<IIHHIIBBHI", b)
    if magic != 0x96F3B83D:
        raise ValueError(f"magic 0x{magic:08x}, not an MCUboot image")
    hashed = hdr + size + prot

    def tlvs(at, want):
        if at + 4 > len(b):
            raise ValueError("cut short")
        m, total = struct.unpack_from("<HH", b, at)
        if m != want or at + total > len(b):
            raise ValueError(f"TLVs at 0x{at:x}: magic 0x{m:04x}, {total} B")
        i, out = at + 4, {}
        while i < at + total:
            if i + 4 > at + total:
                raise ValueError("TLV cut short")
            t, n = struct.unpack_from("<HH", b, i)
            if i + 4 + n > at + total:
                raise ValueError("TLV cut short")
            if t in out:
                raise ValueError(f"TLV 0x{t:x} twice")
            out[t] = b[i + 4:i + 4 + n]
            i += 4 + n
        return out, at + total

    if prot and tlvs(hdr + size, 0x6908)[1] != hashed:
        raise ValueError("protected TLVs: length")
    tlv, end = tlvs(hashed, 0x6907)
    if end != len(b):
        raise ValueError(f"{len(b) - end} B after the image")
    if tlv.get(0x10) != hashlib.sha256(b[:hashed]).digest():
        raise ValueError("the image's hash (TLV 0x10) does not match its bytes")
    if 0x22 not in tlv:
        raise ValueError("not signed (no ECDSA TLV)")
    return {"version": f"{major}.{minor}.{rev}+{build}", "magic": magic, "hdr_size": hdr, "img_size": size, "protected": prot,
            "flags": flags, "tlvs": {t: len(v) for t, v in tlv.items()}, "hash": tlv[0x10], "key": tlv.get(0x01, b"").hex()}


def load(path: Path) -> tuple:
    """(image bytes, image_info) of app_update.bin or a package, checked against the package's manifest"""
    if not zipfile.is_zipfile(path):
        b = path.read_bytes()
        return b, image_info(b)
    with zipfile.ZipFile(path) as z:
        m = json.loads(z.read("manifest.json"))
        if (m.get("transport"), m.get("format")) != ("mcumgr_smp", "mcuboot_zip"):
            raise ValueError("transportMismatch: not an MCUboot package")
        f, = m["files"]
        b = z.read(f["file"])
    info = image_info(b)
    if (f["image_index"], f["size"], f["sha256"], f["mcuboot_hash"]) != \
            (0, len(b), hashlib.sha256(b).hexdigest(), info["hash"].hex()):
        raise ValueError("the package's manifest does not fit its image")
    return b, info


def pack(image: Path, config: Path, out: Path):
    b = image.read_bytes()
    info, c = image_info(b), dict(re.findall(r'^CONFIG_(\w+)="(.*)"$', config.read_text(), re.M))
    m = {"transport": "mcumgr_smp", "format": "mcuboot_zip", "model": c["BT_DIS_MODEL"], "version": c["BT_DIS_FW_REV_STR"],
         "files": [{"file": "app_update.bin", "image_index": 0, "size": len(b), "sha256": hashlib.sha256(b).hexdigest(),
                    "mcuboot_hash": info["hash"].hex()}]}
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in (("app_update.bin", b), ("manifest.json", json.dumps(m, indent=2).encode())):
            z.writestr(zipfile.ZipInfo(name), data, zipfile.ZIP_DEFLATED)  # ZipInfo's fixed date: the same build, the same bytes
    load(out)
    print(f"{out}: {m['model']} {m['version']}, {len(b)} B")


def show_info(b: bytes, i: dict):
    key = "DEVELOPMENT KEY, public: test boards only" if i["key"] == DEV_KEY else "not the development key"
    print(f"magic         0x{i['magic']:08x}  ok\nversion       {i['version']}\nheader        {i['hdr_size']} B, image "
          f"{i['img_size']} B, protected TLVs {i['protected']} B, flags 0x{i['flags']:x}\nTLVs          "
          + ", ".join(f"0x{t:02x} ({n} B)" for t, n in i["tlvs"].items())
          + f"\nTLV 0x10      {i['hash'].hex()}  = the SHA-256 over header + image + protected TLVs\nkey hash      {i['key']}  "
          f"({key})\nfile sha256   {hashlib.sha256(b).hexdigest()}\nsize          {len(b)} B of a {SLOT} B slot: "
          f"{SLOT - len(b)} B left")


# ---- Bluetooth ---------------------------------------------------------------------------------------------------

class Board:
    def __init__(self, name: str, auth: lr_auth.AuthOptions | None = None):
        self.name = name
        self.auth = auth
        self._conn = None
        self.client = None

    async def __aenter__(self) -> Smp:
        self._conn = lr_auth.open_board(self.name, exact=True, auth=self.auth, timeout=20.0)
        try:
            self.client = await self._conn.__aenter__()
        except TimeoutError as e:
            raise SmpError(f"{self.name} not found") from e
        try:
            if not self.client.has_characteristic(CHAR):
                raise SmpError("transportMismatch: no SMP service on this board (no MCUboot: lr_dfu.py is its tool)")
            smp = Smp(
                lambda b: self.client.write_gatt_char(CHAR, b, response=False),
                self.client.max_write_without_response_size(CHAR),
            )
            await self.client.start_notify(CHAR, lambda _, b: smp.feed(b))  # encrypted link (already authed on v2)
        except BaseException:
            await self._conn.__aexit__(None, None, None)
            raise
        return smp

    async def __aexit__(self, *exc):
        if self._conn is not None:
            await self._conn.__aexit__(*exc)


def show_state(images: list):
    for s in images:
        flags = [k for k in ("active", "confirmed", "pending", "permanent") if s.get(k)]
        print(f"slot {s['slot']}  {s.get('version')}  {s.get('hash', b'').hex()[:16]}  {' '.join(flags) or '-'}")


def slot(images: list, n: int) -> dict:
    return next((s for s in images if s["slot"] == n), {})


async def upload(smp: Smp, b: bytes, info: dict):
    t = time.monotonic()
    tty = sys.stdout.isatty()
    await smp.upload(b, lambda off: tty and print(f"\r{off} of {len(b)} B", end="", flush=True))
    await in_second_slot(smp, info)
    s = time.monotonic() - t
    print(f"{chr(13) if tty else ''}{len(b)} B in {s:.0f} s ({len(b) / 1024 / max(s, .001):.1f} KB/s), in the second slot")


async def in_second_slot(smp: Smp, info: dict) -> dict:
    s = slot(await smp.images(), 1)
    if s.get("hash") != info["hash"] or s.get("bootable") is not True:
        raise SmpError("the second slot does not hold this image, ready to start")
    return s


async def mark_test(smp: Smp, info: dict):
    await in_second_slot(smp, info)
    await smp.ask(WRITE, IMG, STATE, {"hash": info["hash"], "confirm": False}, 3)
    s = await in_second_slot(smp, info)
    if s.get("pending") is not True or s.get("permanent"):
        raise SmpError("the second slot is not marked for one test start")


async def ota(board, b: bytes, info: dict, wait_s: float = 180, every_s: float = 3) -> int:
    async with board as smp:
        running = slot(await smp.images(), 0)
        if running.get("active") is not True or running.get("confirmed") is not True:
            raise SmpError("the running image is itself on trial: confirm or reset first")
        if running.get("hash") == info["hash"]:
            print("this image runs already")
            return 0
        await upload(smp, b, info)
        await mark_test(smp, info)
        try:
            await smp.ask(WRITE, OS, RESET, {})
        except SmpError as e:  # it may restart before its answer is out: what runs afterwards tells
            print(f"reset: {e}")
    print("restarting: MCUboot swaps the slots, ~half a minute")
    end, last, started = time.monotonic() + wait_s, None, False
    while time.monotonic() < end:
        await asyncio.sleep(every_s)
        try:
            async with board as smp:
                while time.monotonic() < end:
                    last = slot(await smp.images(), 0)
                    if last.get("hash") != info["hash"] or last.get("active") is not True:
                        # right after the reset the old link or image may still answer; once the new one ran it is a rollback
                        if started or time.monotonic() > end - wait_s / 2:
                            print("ROLLED BACK: the old image runs")
                            return 1
                        break
                    if last.get("confirmed") is True:
                        print(f"done: {info['version']} runs and has confirmed itself")
                        return 0
                    started = True
                    await asyncio.sleep(every_s)
        except Exception as e:  # not up yet, or a link lost in between: bleak has its own errors per system
            print(f"  {type(e).__name__}: {e}"[:100])
    print("NOT CONFIRMED: the new image runs on trial; any reset brings the old one back" if started else "the board did not come back")
    return 1


# ---- selftest ----------------------------------------------------------------------------------------------------

def _fake_image(body: bytes, prot: bytes = b"") -> bytes:
    p = struct.pack("<HH", 0x6908, 4 + len(prot)) + prot if prot else b""
    b = struct.pack("<IIHHIIBBHI", 0x96F3B83D, 0, 32, len(p), len(body), 0, 27, 1, 2, 3) + bytes(4) + body + p
    t = b"".join(struct.pack("<HH", k, len(v)) + v for k, v in ((0x10, hashlib.sha256(b).digest()), (1, bytes(32)), (0x22, bytes(70))))
    return b + struct.pack("<HH", 0x6907, 4 + len(t)) + t


class _FakeBoard:
    """A board's SMP side as NCS 2.7 has it: writes put together by the header's length in a 512 B buffer, one write in
    `lose` lost, answers in 20-byte notifications and open-ended maps"""

    def __init__(self, old: bytes, max_write: int = 180, lose: int = 23, **how):
        self.slots, self.max_write, self.lose, self.how = [old, b""], max_write, lose, how
        self.confirmed, self.pending, self.reads, self.writes, self.rx = not how.get("trial"), False, 0, 0, b""
        self.part, self.want, self.tests, self.resets, self.sha, self.ran = b"", 0, 0, 0, None, False

    async def __aenter__(self):
        self.smp = Smp(self.write, self.max_write, timeout=0.02)
        self.smp.gap = 0
        return self.smp

    async def __aexit__(self, *_):
        pass

    def images(self):
        out = [{"slot": 0, "version": "1", "hash": image_info(self.slots[0])["hash"], "bootable": True, "active": True,
                "confirmed": self.confirmed, "pending": False, "permanent": False}]
        if self.slots[1]:
            out.append({"slot": 1, "version": "1", "hash": image_info(self.slots[1])["hash"], "active": False, "confirmed": False,
                        "bootable": not self.how.get("unbootable"), "pending": self.pending,
                        "permanent": self.pending and bool(self.how.get("permanent"))})
        return out

    async def write(self, b):
        assert 0 < len(b) <= self.max_write
        self.writes += 1
        if self.writes % self.lose == 0:
            return
        if not self.part:
            self.want = 8 + int.from_bytes(b[2:4], "big") if len(b) >= 8 else 0
            if self.want > BUF or len(b) > self.want:
                return
        elif len(self.part) + len(b) > self.want:
            self.part = b""
            return
        self.part += b
        if len(self.part) == self.want:
            f, self.part = self.part, b""
            self.request(f)

    def request(self, f):
        op, _, _, group, seq, cmd = struct.unpack(">BBHHBB", f[:8])
        try:
            v = uncbor(f[8:])
        except ValueError:
            return
        op &= 7
        if (op, group, cmd) == (READ, OS, PARAMS):
            a = b"\xbf" + cbor("buf_size") + cbor(BUF) + cbor("buf_count") + cbor(3) + b"\xff"
        elif (op, group, cmd) == (READ, IMG, STATE):
            self.reads += 1
            if self.ran and not self.confirmed and self.reads > 3:
                if self.how.get("rolls_back"):
                    self.slots, self.confirmed = self.slots[::-1], True
                elif not self.how.get("holds"):
                    self.confirmed = True
            a = b"\xbf" + cbor("images") + b"\x9f" + b"".join(map(cbor, self.images())) + b"\xff" + cbor("new") + b"\xf7\xff"
        elif (op, group, cmd) == (WRITE, IMG, UPLOAD):
            if v["off"] == 0:
                assert len(v["data"]) >= 32 and v["image"] == 0
                if v["sha"] != self.sha:
                    self.sha, self.len, self.rx = v["sha"], v["len"], b""
            if v["off"] == len(self.rx):
                assert len(v["data"]) % 8 == 0 or len(self.rx) + len(v["data"]) == self.len
                self.rx += v["data"]
            a = {"off": len(self.rx)}
            if len(self.rx) == self.len:
                assert hashlib.sha256(self.rx).digest() == self.sha
                self.slots[1] = self.rx
                if "match" in self.how:
                    a["match"] = self.how["match"]
            a = cbor(a)
        elif (op, group, cmd) == (WRITE, IMG, STATE):
            assert v == {"hash": image_info(self.slots[1])["hash"], "confirm": False}
            self.tests += 1
            self.pending, a = True, cbor({})
        elif (op, group, cmd) == (WRITE, OS, RESET):
            assert self.pending
            self.resets += 1
            self.slots, self.pending, self.confirmed, self.ran, self.reads = self.slots[::-1], False, False, True, 0
            if self.how.get("quick"):
                return
            a = cbor({})
        else:
            a = b"\xbf" + cbor("err") + cbor({"group": group, "rc": 8}) + b"\xff"
        out = struct.pack(">BBHHBB", 1 << 3 | op + 1, 0, len(a), group, seq, cmd) + a
        for i in range(0, len(out), 20):
            self.smp.feed(out[i:i + 20])


def selftest(real: Path | None):
    import tempfile

    def raises(f, *a):
        try:
            f(*a)
        except (ValueError, SmpError) as e:
            return str(e)
        raise AssertionError(f"{f.__name__} passed")

    # RFC 8949, appendix A
    for v, h in ((0, "00"), (23, "17"), (24, "1818"), (1000, "1903e8"), (1000000, "1a000f4240"), (1000000000000, "1b000000e8d4a51000"),
                 (-1, "20"), (-1000, "3903e7"), (False, "f4"), (True, "f5"), (b"\1\2\3\4", "4401020304"), ("ü", "62c3bc"), ({}, "a0")):
        assert cbor(v).hex() == h and uncbor(bytes.fromhex(h)) == v, v
    assert uncbor(bytes.fromhex("bf61610161629f0203ffff")) == {"a": 1, "b": [2, 3]}
    assert uncbor(bytes.fromhex("a26161016162820203")) == {"a": 1, "b": [2, 3]}
    assert uncbor(bytes.fromhex("bf6346756ef563416d7421ff")) == {"Fun": True, "Amt": -2}
    for h in ("", "18", "44010203", "bf6161", "bf6161ff", "a1ff", "ff", "0000", "5f4101ff", "fb3ff199999999999a", "1c"):
        raises(uncbor, bytes.fromhex(h))
    assert uncbor(bytes.fromhex("a16161f7")) == {"a": None}

    # docs/PROTOCOLS.md 10's vectors, the apps' and the server's too
    def plain(v):
        if isinstance(v, dict):
            return bytes.fromhex(v["$bytes_hex"]) if "$bytes_hex" in v else {k: plain(x) for k, x in v.items()}
        return [plain(x) for x in v] if isinstance(v, list) else v
    vec = json.loads((Path(__file__).resolve().parents[2] / "docs/test-vectors/mcumgr_smp_v1.json").read_text())
    for x in vec["cbor_vectors"]:
        v, b = plain(x["value"]), bytes.fromhex(x["cbor_hex"])
        assert uncbor(b) == v and cbor(v) == b, x["name"]
    for x in vec["cbor_decode_only_vectors"]:
        assert uncbor(bytes.fromhex(x["cbor_hex"])) == plain(x["expected"]), x["name"]
    for x in vec["smp_frames"]:
        b = bytes.fromhex(x["frame_hex"])
        assert uncbor(b[8:]) == plain(x["body"]), x["name"]
        assert cbor(plain(x["body"])) == b[8:] and frame(x["op"], x["group"], x["id"], x["seq"], plain(x["body"]))[1:] == b[1:], x["name"]
    for x in vec["mcuboot_images"]:
        b = bytes.fromhex(x["image_hex"]).replace(b"\x24\0\x40\0", b"\x22\0\x40\0")  # signed with Ed25519: our boards take ECDSA
        if x["expect_valid"]:
            assert image_info(b)["hash"].hex() == x["mcuboot_hash_hex"], x["name"]
        else:
            raises(image_info, b)
    for x in vec["reassembly_vectors"]:
        s = Smp(None, 20)
        for c in x["chunks_hex"]:
            s.feed(bytes.fromhex(c))
        want = bytes.fromhex(x["expected_frame_hex"]) if x["expect_ok"] else None
        assert s.got.qsize() == 1 and s.got.get_nowait() == want, x["name"]

    async def pieces(x):
        out = []

        async def send(b):
            out.append(b.hex())
        await Smp(send, x["att_payload"]).write(bytes.fromhex(x["frame_hex"]))
        assert out == x["write_chunks_hex"], x["name"]
    for x in vec["write_fragmentation_vectors"]:
        asyncio.run(pieces(x))

    old, new = _fake_image(b"old" * 100), _fake_image(bytes(range(256)) * 9 + b"odd", struct.pack("<HH", 0x50, 4) + b"prot")
    i = image_info(new)
    assert (i["version"], i["hdr_size"], i["protected"]) == ("27.1.2+3", 32, 12)
    assert "magic" in raises(image_info, b"\0" + new[1:])
    for at in (40, 24, 32 + 2307 + 8):  # the image, the header, a protected TLV: one bit each
        assert "hash" in raises(image_info, new[:at] + bytes([new[at] ^ 1]) + new[at + 1:]), at
    for cut in (10, 40, len(new) - 1):
        raises(image_info, new[:cut])
    raises(image_info, new + b"\0")

    big = _fake_image(bytes(range(251)) * 60)
    bi = image_info(big)

    async def smp():
        async def stops(board, what):
            try:
                await ota(board, big, bi)
            except SmpError as e:
                assert what in str(e), e
            else:
                raise AssertionError(what)
            return board

        for size, lose in ((20, 101), (100, 31), (180, 23), (495, 11)):  # MTU 23 and up, a write lost now and then
            board = _FakeBoard(old, size, lose)
            assert await ota(board, big, bi, wait_s=5, every_s=0.01) == 0 and board.slots == [big, old], size
            assert (board.tests, board.resets) == (1, 1)
        for kw, code in (({"holds": 1}, 1), ({"rolls_back": 1}, 1), ({"match": True}, 0), ({"quick": 1}, 0)):
            assert await ota(_FakeBoard(old, **kw), big, bi, wait_s=1, every_s=0.01) == code, kw
        # the slot holds the same hash, and the board says its bytes are wrong: neither a test nor a reset
        board = await stops(_FakeBoard(old, match=False), "match: false")
        assert board.slots[1] == big and (board.tests, board.resets) == (0, 0)
        board = await stops(_FakeBoard(old, unbootable=1), "ready to start")
        assert (board.tests, board.resets) == (0, 0)
        assert (await stops(_FakeBoard(old, permanent=1), "one test start")).resets == 0
        for running in (old, big):  # on trial, be it the same image: nothing sent, and no "runs already"
            board = await stops(_FakeBoard(running, trial=1), "on trial")
            assert not board.rx and not board.tests
        board = _FakeBoard(big)
        assert await ota(board, big, bi) == 0 and not board.rx  # nothing sent
        async with board as s:
            try:
                await s.ask(WRITE, 9, 9, {}, 3)
            except SmpError as e:
                assert "group 9 error 8" in str(e)
            else:
                raise AssertionError
        board = _FakeBoard(old, 20, 10 ** 9)
        async with board as s:  # a cut upload goes on, past the piece of a request the lost link left in the board's buffer
            board.sha, board.len, board.rx = hashlib.sha256(big).digest(), len(big), big[:1600]
            board.part, board.want = frame(WRITE, IMG, UPLOAD, 9, {"off": 1600, "data": bytes(400)})[:100], 419
            seen = []
            await s.upload(big, seen.append)
            assert seen[0] == 1600 and seen[-1] == len(big) and board.slots[1] == big
    import contextlib, io
    with contextlib.redirect_stdout(io.StringIO()):
        asyncio.run(smp())

    with tempfile.TemporaryDirectory() as d:
        d = Path(d)
        (d / "a.bin").write_bytes(real.read_bytes() if real else new)
        (d / ".config").write_text('CONFIG_BT_DIS_MODEL="LR-R2C"\nCONFIG_BT_DIS_FW_REV_STR="20270101.000000-abc"\n')
        pack(d / "a.bin", d / ".config", d / "a.zip")
        b, info = load(d / "a.zip")
        with zipfile.ZipFile(d / "a.zip") as z:
            m = json.loads(z.read("manifest.json"))
        assert m == {"transport": "mcumgr_smp", "format": "mcuboot_zip", "model": "LR-R2C", "version": "20270101.000000-abc",
                     "files": [{"file": "app_update.bin", "image_index": 0, "size": len(b), "sha256": hashlib.sha256(b).hexdigest(),
                                "mcuboot_hash": info["hash"].hex()}]}
        for change, want in (({"transport": "x"}, "transportMismatch"), ({"files": [{**m["files"][0], "size": 1}]}, "manifest")):
            with zipfile.ZipFile(d / "b.zip", "w") as z:
                z.writestr("app_update.bin", b)
                z.writestr("manifest.json", json.dumps({**m, **change}))
            assert want in raises(load, d / "b.zip")
        if real:
            assert info["hdr_size"] == 512 and info["img_size"] > 100_000 and len(b) < SLOT
            at = info["hdr_size"] + 1000
            assert "hash" in raises(image_info, b[:at] + bytes([b[at] ^ 1]) + b[at + 1:])
    print("lr_smp.py selftest ok" + (f", {real.name} too" if real else ""))


async def over_ble(a) -> int:
    board = Board(a.name, auth=lr_auth.auth_options_from_args(a))
    if a.cmd in ("upload", "test", "ota"):
        b, info = load(a.file)  # before the board is touched
        if a.cmd == "ota":
            return await ota(board, b, info)
    async with board as smp:
        if a.cmd == "state":
            show_state(await smp.images())
        elif a.cmd == "upload":
            await upload(smp, b, info)
        elif a.cmd == "test":
            await mark_test(smp, info)
            print("marked: it runs at the next reset")
        elif a.cmd == "confirm":
            await smp.ask(WRITE, IMG, STATE, {"confirm": True}, 3)
            show_state(await smp.images())
        else:
            await smp.ask(WRITE, OS, RESET, {})
            print("restarting")
    return 0


def main() -> int:
    if "--selftest" in sys.argv:
        rest = [Path(x) for x in sys.argv[1:] if x != "--selftest"]
        selftest(rest[0] if rest else None)
        return 0
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    for c in ("state", "upload", "test", "confirm", "reset", "ota", "info", "pack"):
        s = sub.add_parser(c)
        if c in ("upload", "test", "ota", "info", "pack"):
            s.add_argument("file", type=Path)
        if c == "pack":
            s.add_argument("--config", type=Path, required=True)
            s.add_argument("-o", dest="out", type=Path, required=True)
        elif c != "info":
            s.add_argument("--name", required=True, help="the board's full Bluetooth name")
            lr_auth.add_auth_args(s)
    a = p.parse_args()
    try:
        if a.cmd == "info":
            show_info(*load(a.file))
        elif a.cmd == "pack":
            pack(a.file, a.config, a.out)
        else:
            return asyncio.run(over_ble(a))
    except (SmpError, lr_auth.AuthError, ValueError, KeyError, OSError) as e:
        print(f"{type(e).__name__}: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
