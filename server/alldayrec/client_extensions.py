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
    if type(op) is not int or not 0x30 <= op <= 0x7F:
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


def action_prompts(raw):
    # Tenant-local copy on every fetch. Even a malformed file cannot turn off
    # confirmation for destructive actions on this server.
    items = raw.get("action_prompts")
    result = dict(items) if isinstance(items, dict) else {}
    for action, label, consequence in (
        ("delete", "删除录音", "所选录音将永久丢失。"),
        ("format", "格式化", "卡上的全部录音将永久丢失。"),
        ("unbind", "解绑", "录音仍留在设备上，不会清空存储卡。"),
    ):
        item = result.get(action)
        default = {"title": label + " · {device_name}", "confirm_label": label, "cancel_label": "取消"}
        prompt = dict(item) if isinstance(item, dict) else {}
        prompt["confirm"] = True
        for branch, body in (
            ("without_pending", "设备{connected}。"),
            ("with_pending", "还有 {pending_count} 段（{pending_bytes}）未上传。"),
        ):
            overrides = prompt.get(branch, {})
            # Leave malformed branches visible so the app uses its local fallback.
            if isinstance(overrides, dict):
                prompt[branch] = {**default, "body": body + consequence, **overrides}
        result[action] = prompt
    return result


def config():
    try:
        raw = json.loads((T().data / "client-config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        raw = {}
    if not isinstance(raw, dict):
        raw = {}
    out = {"action_prompts": action_prompts(raw)}
    for key in ("me_entries", "settings_entries"):
        if items := list(entries(raw.get(key))):
            out[key] = items
    offers = raw.get("device_commands")
    if isinstance(offers, list) and (commands := [cmd for item in offers if (cmd := command(item))]):
        out["device_commands"] = commands
    if update := notice(raw.get("app_update_notice")):
        out["app_update_notice"] = update
    return out
