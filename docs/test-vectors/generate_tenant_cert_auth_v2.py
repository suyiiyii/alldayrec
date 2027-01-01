"""Independent v2 wire reference. Run with uv run --project server python <this file>."""
import hashlib
import json
from pathlib import Path
import struct

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def digest(label):
    return hashlib.sha256(label.encode("utf-8")).digest()


def fixture_key(label):
    # Public test inputs only. Never serialize a signing key.
    return Ed25519PrivateKey.from_private_bytes(digest("LR2/test/" + label))


def message(kind, body):
    frames = [
        (struct.pack("<BBHH", 2, kind, i, len(body)) + body[i:i + 14]).hex()
        for i in range(0, len(body), 14)
    ]
    return {"type": kind, "body": body.hex(), "frames": frames}


def generate():
    issued_at = 1800000000
    expires_at = issued_at + 3153600000
    tenants, phones = {}, {}
    for tenant, uid, devices in [
        ("A", "tenant_a", ["A1", "A2"]),
        ("B", "tenant_b", ["B1"]),
        ("A_prime", "tenant_a", ["A1"]),
    ]:
        root = fixture_key("root/" + tenant)
        public = root.public_key().public_bytes_raw()
        tenants[tenant] = {"tenant_id": uid, "tenant_id_hash": digest(uid).hex(), "tenant_root_pub": public.hex()}
        for device in devices:
            phone = fixture_key("phone/" + device).public_key().public_bytes_raw()
            header = b"\x01" + digest(uid) + public + phone + struct.pack("<QQ", issued_at, expires_at)
            cert = header + root.sign(b"LR2/CERT" + header)
            name = device if tenant != "A_prime" else "A1_prime"
            phones[name] = {"tenant": tenant, "device": device, "phone_pub": phone.hex(), "cert": cert.hex()}

    original = bytes.fromhex(phones["A1"]["cert"])
    invalid = {}
    for field, offset in [("tenant_id_hash", 1), ("phone_pub", 65), ("expires_at", 105)]:
        altered = bytearray(original)
        altered[offset] ^= 1
        invalid[field] = altered.hex()
    invalid["wrong_root"] = (original[:33] + bytes.fromhex(tenants["B"]["tenant_root_pub"]) + original[65:]).hex()

    def trace(name, state, phone, *, outcome=None, error=None):
        entry = phones[phone]
        signing = fixture_key("phone/" + entry["device"])
        challenge = bytes([1, state]) + digest("board/" + name)
        erase = outcome == 3
        ready = bytes([erase]) + digest("link/" + name)
        signed_challenge = challenge
        signed_ready = ready
        if name == "replay":
            signed_challenge = bytes([1, state]) + digest("board/second_phone")
        if name == "tamper_link":
            signed_ready = ready[:-1] + bytes([ready[-1] ^ 1])
        cert = bytes.fromhex(entry["cert"])
        signed_cert = bytes.fromhex(phones["A1_prime"]["cert"]) if name == "replace_cert" else cert
        cert_hash = hashlib.sha256(signed_cert).digest()
        proof = cert + signing.sign(b"LR2/PROOF" + signed_challenge + cert_hash)
        messages = [message(1, b"\x00"), message(2, challenge), message(3, proof)]
        if not error or error[1] == 5:
            secure = signing.sign(b"LR2/SEC" + challenge + signed_ready + cert_hash)
            messages += [message(4, ready), message(5, secure)]
        before = None if state == 0 else "A"
        messages.append(message(7, bytes(error)) if error else message(6, bytes([0, outcome])))
        result = {
            "name": name, "state": state, "anchor": before, "phone": phone, "messages": messages,
            "expected": {
                "status": error[0] if error else 0, "failed_type": error[1] if error else None,
                "outcome": outcome, "state": state if error else 1, "anchor": before if error else entry["tenant"],
                "pairing_allowed": not error or error[1] == 5, "business_allowed": not error,
                "erase_required": int(erase) if not error or error[1] == 5 else None,
                "wipe_completed": erase,
            },
        }
        if signed_challenge != challenge:
            result["signed_challenge"] = signed_challenge.hex()
        if signed_ready != ready:
            result["signed_ready"] = signed_ready.hex()
        if signed_cert != cert:
            result["signed_cert"] = signed_cert.hex()
        return result

    return {
        "protocol_version": 2, "cert_version": 1, "issued_at": issued_at, "expires_at": expires_at,
        "tenants": tenants, "phones": phones, "invalid_certificates": invalid,
        "cases": {
            "claim": [trace("first_phone", 0, "A1", outcome=1)],
            "authorize": [trace("second_phone", 1, "A2", outcome=0)],
            "deny_tenant": [trace("other_tenant", 1, "B1", error=(8, 3))],
            "deny_instance": [trace("other_root", 1, "A1_prime", error=(8, 3))],
            "preserve": [trace("same_owner", 2, "A2", outcome=2)],
            "wipe": [trace("new_tenant", 2, "B1", outcome=3), trace("new_root", 2, "A1_prime", outcome=3)],
            "invalid_proof": [
                trace("replay", 1, "A2", error=(5, 3)),
                trace("tamper_link", 1, "A2", error=(5, 5)),
                trace("replace_cert", 2, "A1", error=(5, 3)),
            ],
        },
    }


if __name__ == "__main__":
    Path(__file__).with_name("tenant_cert_auth_v2.json").write_text(json.dumps(generate(), indent=2) + "\n")
