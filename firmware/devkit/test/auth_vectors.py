"""docs/test-vectors/tenant_cert_auth_v2.json as lines test/auth_check.c reads (C has no JSON here)."""
import json
import pathlib

d = json.loads((pathlib.Path(__file__).parents[3] / "docs/test-vectors/tenant_cert_auth_v2.json").read_text())


def anchor(name):
    return d["tenants"][name]["tenant_id_hash"] + d["tenants"][name]["tenant_root_pub"] if name else "-"


def num(v):
    return -1 if v is None else int(v)


for i, phone in enumerate(("A1", "A2", "B1", "A1_prime")):
    print("cert", i, d["phones"][phone]["cert"])
for cert in d["invalid_certificates"].values():
    print("bad", cert)
for group in d["cases"].values():
    for c in group:
        e = c["expected"]
        print("case", c["name"], c["state"], anchor(c["anchor"]), e["status"], e["failed_type"] or 0, num(e["outcome"]),
              e["state"], anchor(e["anchor"]), num(e["pairing_allowed"]), num(e["business_allowed"]),
              num(e["erase_required"] or 0), num(e["wipe_completed"]))
        # the board's two random numbers, which the case gives: CHALLENGE's from its 3rd byte, READY's from its 2nd
        said = {m["type"]: m["body"] for m in c["messages"]}
        print("nonces", said[2][4:] + said.get(4, "00" * 33)[2:])
        for m in c["messages"]:
            print(m["type"], m["body"], *m["frames"])
        print("end")
