"""Optional, per-tenant additions to the installed app. Read on each config poll."""
import base64
import json
import os
import re
from urllib.parse import unquote, urlsplit

from alldayrec.tenant import T

ME = frozenset("upload todos saved incoming import".split())
SETTINGS = frozenset("copies language lock_screen_talk terms connect_ai audio_retention clear_voiceprints "
                     "check_update terms_of_service progress".split())
FIXED = ME | SETTINGS | frozenset("account connect logout source recorder settings permissions phone_recording "
                                 "version_licenses privacy interface".split())


# Reject misleading labels even when an installed client predates the UI allowlist.
RESERVED_LABELS = frozenset("""
我的 账号 连接服务器 退出登录 录音设备 设置 权限 手机录音参数 版本与开源许可 隐私政策 界面 app界面 网页界面
返回app界面 录音来源 系统权限 隐私说明 版本与许可 me account connecttoaserver signout recorder settings
permissions phonerecordingdetails versionandlicenses privacypolicy interface appinterface webinterface
backtoapp recordingsource
""".split())


CAPTURE_UPLOAD_INT_SPECS = (
    ("batch_max", 1, 60),
    ("batch_gap_ms", 1, 3000),
    ("connect_timeout_s", 3, 60),
    ("read_timeout_s", 5, 180),
    ("retry_min_s", 1, 30),
    ("retry_max_s", 5, 300),
    ("refused_cooldown_s", 30, 86400),
    ("phone_gain_db", -12, 12),
    ("opus_bitrate_bps", 12000, 64000),
    ("bean_join_timeout_s", 15, 240),
    ("bean_join_late_s", 5, 120),
    ("bean_join_reopens", 0, 8),
    ("bean_reopens", 0, 16),
    ("bean_file_retries", 0, 10),
    ("bean_day_tries", 1, 30),
    ("bean_packet_gap_ms", 0, 200),
    ("bean_file_gap_ms", 0, 2000),
    ("low_battery_pct", 1, 100),
    ("pending_age_s", 30, 86400),
    ("recorder_backlog_s", 60, 86400),
    ("pause_s", 1, 86400),
)
ANDROID_AUDIO_SOURCES = frozenset({"MIC", "VOICE_RECOGNITION", "UNPROCESSED"})
_INT_RE = re.compile(r"^-?[0-9]+$")


def valid_label(value):
    return (isinstance(value, str) and value.strip()
            and re.sub(r"[\s\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff]", "", value.lower()) not in RESERVED_LABELS)


def _normalize_capture_upload_relations(out):
    if "retry_min_s" in out and "retry_max_s" in out and out["retry_max_s"] < out["retry_min_s"]:
        out["retry_max_s"] = out["retry_min_s"]
    if "bean_join_timeout_s" in out and "bean_join_late_s" in out and out["bean_join_late_s"] > out["bean_join_timeout_s"]:
        out["bean_join_late_s"] = out["bean_join_timeout_s"]
    return out


def capture_upload(item):
    """Validate and clamp the 22 capture/upload parameters (PROTOCOLS.md §2.7).
    Protocol-fixed values (frame length, sample rate, clock alignment) are never accepted."""
    if not isinstance(item, dict):
        return None
    out = {}
    for key, lo, hi in CAPTURE_UPLOAD_INT_SPECS:
        val = item.get(key)
        if type(val) is int:
            out[key] = max(lo, min(val, hi))
    src = item.get("android_audio_source")
    if isinstance(src, str) and src in ANDROID_AUDIO_SOURCES:
        out["android_audio_source"] = src
    return _normalize_capture_upload_relations(out) or None


def _capture_upload_from_env():
    out = {}
    raw_json = os.environ.get("CAPTURE_UPLOAD_JSON")
    if raw_json:
        try:
            parsed = json.loads(raw_json)
        except (ValueError, RecursionError):
            parsed = None
        if valid := capture_upload(parsed):
            out.update(valid)
    for key, lo, hi in CAPTURE_UPLOAD_INT_SPECS:
        raw = os.environ.get(f"CAPTURE_UPLOAD_{key.upper()}")
        if raw is not None and _INT_RE.fullmatch(raw.strip()):
            try:
                val = int(raw.strip())
            except ValueError:
                continue
            out[key] = max(lo, min(val, hi))
    raw_src = os.environ.get("CAPTURE_UPLOAD_ANDROID_AUDIO_SOURCE")
    if raw_src is not None and raw_src.strip() in ANDROID_AUDIO_SOURCES:
        out["android_audio_source"] = raw_src.strip()
    return _normalize_capture_upload_relations(out)


def capture_upload_config(raw=None):
    """Effective capture_upload overrides for the active tenant (env defaults + tenant client-config.json)."""
    out = _capture_upload_from_env()
    data = read_config() if raw is None else (raw if isinstance(raw, dict) else {})
    if tenant_cu := capture_upload(data.get("capture_upload")):
        out.update(tenant_cu)
    return _normalize_capture_upload_relations(out) or None


def local_path(value):
    if not isinstance(value, str) or not value.startswith("/") or re.search(r"[\x00-\x20\\\x7f]", value):
        return False
    path = re.split("[?#]", value, 1)[0]
    if re.search(r"%(?![0-9a-fA-F]{2})|%(?:2f|5c|25)", path, re.I):
        return False
    try:
        path = unquote(path, errors="strict")
    except UnicodeError:
        return False
    return not (re.search(r"[\\\x00-\x1f\x7f\u0085\u2028\u2029]|%[0-9a-fA-F]{2}|^/[A-Za-z][A-Za-z0-9+.-]*:", path)
                or path.startswith("//") or ".." in path.split("/"))


def ui_rows(items, ids=None):
    seen = set()
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict):
            continue
        key = item.get("id")
        if not isinstance(key, str) or key in seen:
            continue
        row = {"id": key}
        if ids is None:
            if key == "me" or not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", key):
                continue
            if isinstance(item.get("icon"), str):
                row["icon"] = item["icon"]
        elif key not in ids:
            continue
        elif "hidden" in item:
            if type(item["hidden"]) is not bool:
                continue
            row["hidden"] = item["hidden"]
        if ids is None or "title" in item:
            title = item.get("title")
            if not isinstance(title, dict):
                continue
            labels = {k: title[k] for k in ("zh", "en") if k in title}
            if not labels or not all(valid_label(v) for v in labels.values()):
                continue
            row["title"] = {k: v.strip() for k, v in labels.items()}
        if ids is None or "path" in item:
            if not local_path(item.get("path")):
                continue
            row["path"] = item["path"]
        seen.add(key)
        yield row
        if ids is None and len(seen) == 4:
            break


def entries(items):
    seen = set()
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict) or not local_path(item.get("path")):
            continue
        title, icon = item.get("title"), item.get("icon")
        if valid_label(title):
            key = item.get("id")
            valid = isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9._-]{1,64}", key)
            if valid and key in FIXED:
                continue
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


def read_config():
    try:
        raw = json.loads((T().data / "client-config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        return {}
    return raw if isinstance(raw, dict) else {}


def retention_options(raw):
    values = raw.get("audio_retention_options")
    valid = [x for x in values if x is None or type(x) is int and 0 <= x <= 36500] if isinstance(values, list) else []
    if not valid:
        return []
    return list(dict.fromkeys([*valid, None, 90, 30, 0]))


def config():
    raw = read_config()
    out = {"action_prompts": action_prompts(raw)}
    for key, ids in (("tabs", None), ("me_items", ME), ("settings_items", SETTINGS)):
        if rows := list(ui_rows(raw.get(key), ids)):
            out[key] = rows
    if options := retention_options(raw):
        out["audio_retention_options"] = options
    page = raw.get("fullscreen_web")
    if isinstance(page, dict) and local_path(page.get("path")):
        out["fullscreen_web"] = {"path": page["path"]}
    if raw.get("ui_mode") in ("app", "web"):
        out["ui_mode"] = raw["ui_mode"]
    for key in ("me_entries", "settings_entries"):
        if items := list(entries(raw.get(key))):
            out[key] = items
    offers = raw.get("device_commands")
    if isinstance(offers, list) and (commands := [cmd for item in offers if (cmd := command(item))]):
        out["device_commands"] = commands
    if update := notice(raw.get("app_update_notice")):
        out["app_update_notice"] = update
    if cu := capture_upload_config(raw):
        out["capture_upload"] = cu
    return out
