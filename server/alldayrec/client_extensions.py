"""Optional, per-tenant additions to the installed app. Read on each config poll."""
import base64
import json
import re
from urllib.parse import unquote, urlsplit

from alldayrec.tenant import T


def local_path(value):
    if not isinstance(value, str) or not value.startswith("/") or re.search(r"[\x00-\x20\\\x7f]", value):
        return False
    path = unquote(re.split("[?#]", value, 1)[0])
    return not re.match(r"^/[A-Za-z][A-Za-z0-9+.-]*:", path) and not path.startswith("//") and "\\" not in path and ".." not in path.split("/")


def entries(items):
    seen = set()
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict) or not local_path(item.get("path")):
            continue
        title, icon = item.get("title"), item.get("icon")
        if isinstance(title, str) and title.strip():
            key = item.get("id")
            valid = isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9._-]{1,64}", key)
            identity = key if valid else item["path"]
            if identity not in seen:
                seen.add(identity)
                yield {"title": title.strip(), "icon": icon if isinstance(icon, str) else "link", "path": item["path"],
                       **({"id": key} if valid else {})}


def notice(item):
    fields = ("title", "body", "min_version")
    if not isinstance(item, dict) or not all(isinstance(item.get(k), str) and item[k].strip() for k in fields):
        return None
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", item["min_version"]):
        return None
    out = {k: item[k] for k in fields}
    url = item.get("url")
    if isinstance(url, str) and not re.search(r"[\x00-\x20\\\x7f]", url):
        try:
            uri = urlsplit(url)
            if uri.scheme in ("http", "https") and uri.hostname and uri.username is None:
                out["url"] = url
        except ValueError:
            pass
    return out


def command(item):
    """An offer for a same-origin page to pass to device_command. Polling never executes it."""
    if not isinstance(item, dict):
        return None
    op, cid, device = item.get("op"), item.get("command_id"), item.get("device")
    if type(op) is not int or not 0x40 <= op <= 0x5F:
        return None
    if not isinstance(cid, str) or not re.fullmatch(r"[A-Za-z0-9._:-]{8,64}", cid):
        return None
    if "device" in item and (not isinstance(device, str) or not re.fullmatch(r"LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}", device)):
        return None
    payload, timeout = item.get("payload_b64", ""), item.get("timeout_ms", 10000)
    if not isinstance(payload, str) or len(payload) > 320 or type(timeout) is not int or type(item.get("expect_reply", True)) is not bool:
        return None
    try:
        if base64.b64encode(base64.b64decode(payload, validate=True)).decode() != payload:
            return None
    except ValueError:
        return None
    return {"command_id": cid, "op": op, "kind": "silent" if item.get("kind") == "silent" else "confirm",
            "payload_b64": payload, "timeout_ms": max(1000, min(timeout, 30000)), "expect_reply": item.get("expect_reply", True),
            **{k: item[k] for k in ("device", "title", "body", "confirm_label", "cancel_label") if isinstance(item.get(k), str)}}


def config():
    try:
        raw = json.loads((T().data / "client-config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        return {}
    if not isinstance(raw, dict):
        return {}
    out = {}
    for key in ("me_entries", "settings_entries"):
        if items := list(entries(raw.get(key))):
            out[key] = items
    offers = raw.get("device_commands")
    if isinstance(offers, list) and (commands := [cmd for item in offers if (cmd := command(item))]):
        out["device_commands"] = commands
    if update := notice(raw.get("app_update_notice")):
        out["app_update_notice"] = update
    return out
