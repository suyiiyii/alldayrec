"""Write the HTTP API reference (docs/reference/api.md, docs/en/reference/api.md) from the server's OpenAPI, and the
MCP tool table (docs/parts/mcp-tools.md) from mcp_server.TOOL_LIST. Run from the repo root, in the server's env:

    uv run --project server python docs/gen-api.py

The docs workflow runs it before every build; the output is checked in so the site also builds without Python.
"""
import re
import sys
import warnings
from pathlib import Path

DOCS = Path(__file__).resolve().parent
warnings.filterwarnings("ignore")  # FastAPI: GET and DELETE /mcp share one function, so one operation id

from alldayrec import mcp_server, server  # noqa: E402


KEEP = re.compile(r"^/(api/|mcp$|app\.apk$)")  # the rest are the web app's pages and its built assets
INCIDENT = re.compile(r"\s*\(\d{1,2}-\d{2}: [^)]*\)")  # "(10-07: what happened)": history, not interface


def cell(s: str) -> str:
    """One table cell: on one line, | escaped, and < outside `code` escaped (Vue reads S<n> as a tag)."""
    parts = " ".join(s.split()).replace("|", "\\|").split("`")
    return "`".join(p if i % 2 else p.replace("<", "&lt;") for i, p in enumerate(parts))


def first_sentence(doc: str) -> str:
    text = INCIDENT.sub("", " ".join((doc or "").split()))
    m = re.search(r"(?<=\.)\s+(?=[A-Z`(])", text)  # ends at ". X"; "e.g. x" and "a.b" stay inside
    return cell(text[: m.start()] if m else text)


def type_of(schema: dict) -> str:
    if "anyOf" in schema:
        return " \\| ".join(type_of(s) for s in schema["anyOf"] if s.get("type") != "null")
    if "$ref" in schema:
        return schema["$ref"].rsplit("/", 1)[-1]
    if schema.get("type") == "array":
        return f"{type_of(schema.get('items', {}))}[]"
    return schema.get("type", "any")


def params(op: dict, spec: dict) -> str:
    out = []
    for p in op.get("parameters", []):
        opt = "" if p.get("required") else "?"
        out.append(f"`{p['name']}{opt}` ({p['in']}, {type_of(p['schema'])})")
    body = op.get("requestBody", {}).get("content", {}).get("application/json", {}).get("schema")
    if body:
        name = type_of(body)
        model = spec.get("components", {}).get("schemas", {}).get(name.removesuffix("[]"), {})
        fields = ", ".join(f"`{k}`" for k in model.get("properties", {}))
        out.append(f"body: JSON {name}" + (f" {{{fields}}}" if fields else ""))
    return "<br>".join(out) or "—"


def api_tables(none: str, head: str) -> str:
    spec = server.app.openapi()
    out = []
    for path, ops in spec["paths"].items():
        if not KEEP.match(path):
            continue
        out += [f"### `{path}`", "", head, "|---|---|---|"]
        for method, op in ops.items():
            out.append(f"| `{method.upper()}` | {first_sentence(op.get('description', '')) or none} | {params(op, spec)} |")
        out.append("")
    return "\n".join(out)


ZH = """---
type: reference
---

# HTTP API

<!-- 由 docs/gen-api.py 从服务端的 OpenAPI 生成，不要手改。 -->

这一页由 [`docs/gen-api.py`](https://github.com/suyiiyii/alldayrec/blob/main/docs/gen-api.py) 从服务端的 OpenAPI 生成。
说明是各个接口函数文档字符串的第一句（英文）。

## 认证

- 除了 `GET /api/health`、显式启用的直连配对入口（`POST /api/pair/request`、`GET /api/pair/status/{{request_id}}`、`POST /api/pair/verify`）（以及自定义 `AuthProvider` / `VoiceprintPolicyProvider` 显式声明的公开路径），每个请求都要带一个租户的 token：请求头 `Authorization: Bearer <token>`，或者 cookie `token`；集成方也可通过 `auth.install_provider()` 注入自定义鉴权与最小权限 scope 检查（未授权返回 403 / WebSocket 4403）。
- 任何一个 GET 页面带上 `?token=<token>` 打开一次，服务器会设置一年有效的 cookie，再 303 跳转到去掉 token 的地址。
- 没有有效 token：HTTP 返回 401，WebSocket 以 4401 关闭。
- `tenants.json` 里只有一个租户、且它的 token 为空时，不做认证。
- 写固件的接口（`POST /api/firmware`、`PATCH /api/firmware/{{model}}/{{version}}`）另外要 `X-Firmware-Token: <FIRMWARE_TOKEN>`。

- `GET /api/client-config` 的 `recorder_ownership` 提供 `protocol_versions: [2]`、`certificate_endpoint`、`instance_id`、`tenant_uid`、配置格式 `ownership_version: 1` 和 `permissions: ["use"]`。
- `POST /api/recorder-ownership/certificate` 要求有 `use` 权限的 Bearer 凭据，不能只用 cookie。JSON 仅含 `phone_pub`（32 字节原始 Ed25519 公钥，无填充 Base64url），响应的 `cert` 为同编码的 177 字节离线证书。

## 时刻和本地日期

- REST 请求带 `X-Time-Format: utc` 或查询参数 `time=utc`，网页推送连接用 `/ws?time=utc`。时刻返回 RFC 3339 UTC 字符串（后缀 `Z`）。未协商时沿用服务器当地时间。Unix 数值、时长、纯日期和 ID 保持原样。
- `/api/sentences`、`/api/conversations`、`/api/sounds/day` 和 `/api/recap` 优先使用 `from`（含）和 `to`（不含）。分别取设备日历当天和次日的零点，转换成带偏移的时刻。不要固定加 24 小时。对话按开始时刻归属，回顾只复用覆盖区间相同的缓存。
- 按日查询也可传 `date=YYYY-MM-DD`。上述接口、`/api/days`、`/api/calendar`、`/api/search`、`/api/ask`、`/api/ask/stream` 和 `/mcp` 支持查询参数 `tz`（如 `Asia/Shanghai`），可回退到 `tz_offset_min`（东为正，如 `480`）。不提供时沿用账号时区，未设置的账号使用服务器日历。查看时区不会修改账号设置。固定偏移无法表达夏令时变化。
- 按时间翻页时原样回传末条的 `start` 和 `id` 作为 `before` 和 `before_id`。声音搜索提前暂停时改用响应头 `X-Searched-To` 和 `X-Searched-Id`。

## 不在下表里的

- 请求体是原始字节、不在 OpenAPI 里的：`POST /api/chunks` 的请求体是一个完整的音频文件，`POST /api/firmware` 的请求体是一个固件包。
- 返回的内容：表里只有请求。上传录音时用到的两个：`POST /api/chunks` 返回 `{{"seconds": 这块的秒数, "slice": {{…}}}}`，`GET /api/client-config` 返回 `{{"slice": {{…}}, "client_perf": <布尔值>, "web_views": [<`/me?view=` 认得的视图>]}}`。`slice` 是 App 现在每块音频该切的秒数（`foreground`、`background`、`screenOff`）；实时页 `/live` 开着时，`background` 和 `screenOff` 不超过 `SLICE_WATCHED_S`（见[配置](./configuration.md)）。
- `GET /ws`：WebSocket，服务器向网页推送这个租户的更新。
- `GET /api/ask/voice/ws`：WebSocket，说出的问题边说边识别。网页发二进制消息（16 kHz 单声道 int16 PCM，小端，约每 0.1 秒一块），松手时发 `{{"type": "end"}}`（可带 `diag`：麦克风的采样率、帧数、电平等，只进服务器日志，不含声音），要取消就直接关掉连接（关闭原因写进日志和调用记录）；服务器推回 `{{"type": "partial", "text"}}`（到目前为止听到的字），最后一条 `{{"type": "final", "text"}}`（没听到字时为空）或 `{{"type": "error", "error"}}`，然后关闭。最多 60 秒音频。
- 网页本身的路由（`/`、`/live`、`/conversations` 等）和 `/assets/*`，见[网页与 App](./web-and-app.md)。

## 接口

参数写法：`名字?` 表示可选；括号里是位置（query、path）和类型。

{tables}"""


EN = """---
type: reference
---

# HTTP API

<!-- Generated by docs/gen-api.py from the server's OpenAPI; do not edit by hand. -->

This page is generated by [`docs/gen-api.py`](https://github.com/suyiiyii/alldayrec/blob/main/docs/gen-api.py) from
the server's OpenAPI. Each description is the first sentence of the endpoint function's docstring.

## Authentication

- Every request except `GET /api/health` and the opt-in direct pairing endpoints (`POST /api/pair/request`, `GET /api/pair/status/{{request_id}}`, `POST /api/pair/verify`) (and any public paths declared by a plugged `AuthProvider` / `VoiceprintPolicyProvider`) needs a tenant's token: the header `Authorization: Bearer <token>`, or the cookie `token`. External deployments can also register a custom `AuthProvider` via `auth.install_provider()` with least-privilege scope enforcement (403 / WebSocket 4403 on unauthorized routes).
- Open any GET page once with `?token=<token>`: the server sets a cookie valid for a year and redirects (303) to the address without the token.
- Without a valid token, HTTP answers 401 and a WebSocket is closed with 4401.
- When `tenants.json` has a single tenant whose token is empty, there is no authentication.
- The firmware writes (`POST /api/firmware`, `PATCH /api/firmware/{{model}}/{{version}}`) also need `X-Firmware-Token: <FIRMWARE_TOKEN>`.

- In `GET /api/client-config`, `recorder_ownership` provides `protocol_versions: [2]`, `certificate_endpoint`, `instance_id`, `tenant_uid`, the config schema `ownership_version: 1`, and `permissions: ["use"]`.
- `POST /api/recorder-ownership/certificate` requires a Bearer credential with `use` permission. Cookies alone are insufficient. Send only `phone_pub` (32 raw Ed25519 bytes) in JSON. Both the public key and the returned 177-byte offline `cert` use unpadded Base64url.

## Instants and calendar days

- Send `X-Time-Format: utc` or `time=utc` on REST requests and connect to `/ws?time=utc` for RFC 3339 UTC timestamps ending in `Z`. Older clients keep server wall times. Epoch numbers, durations, dates and IDs stay unchanged.
- For `/api/sentences`, `/api/conversations`, `/api/sounds/day` and `/api/recap`, pass both `from` (inclusive) and `to` (exclusive) as offset timestamps. These take precedence over `date`. Construct both local midnights separately because a day can span 23 or 25 hours. Conversations belong to their start day. Only an identical interval can reuse a cached recap.
- Alternatively, send `date=YYYY-MM-DD`. These routes, `/api/days`, `/api/calendar`, `/api/search`, `/api/ask`, `/api/ask/stream` and `/mcp` accept the query parameter `tz` (e.g. `America/New_York`) with a fallback `tz_offset_min` (minutes east of UTC). The account calendar defaults to the server zone. A viewer override never changes the account setting. Fixed offsets cannot represent daylight saving transitions.
- For chronological pagination, echo the last `start` and `id` as `before` and `before_id`. When a sound scan pauses early, use its `X-Searched-To` and `X-Searched-Id` headers instead.

## Not in the tables

- Bodies of raw bytes, which OpenAPI does not describe: the body of `POST /api/chunks` is one whole audio file, the body of `POST /api/firmware` a firmware package.
- What the endpoints answer: the tables give only the requests. The two used when uploading audio: `POST /api/chunks` answers `{{"seconds": the piece's seconds, "slice": {{…}}}}`, `GET /api/client-config` answers `{{"slice": {{…}}, "client_perf": <bool>, "web_views": [<the views `/me?view=` knows>]}}`. `slice` holds the seconds per piece the apps cut now (`foreground`, `background`, `screenOff`); while the 实时 (Live) page `/live` is open, `background` and `screenOff` are at most `SLICE_WATCHED_S` (see [Configuration](./configuration.md)).
- `GET /ws`: a WebSocket on which the server pushes the tenant's updates to the web pages.
- `GET /api/ask/voice/ws`: a WebSocket that hears a spoken question while it is said. The page sends binary messages (16 kHz mono int16 PCM, little-endian, a block about every 0.1 s) and `{{"type": "end"}}` when the user lets go (optionally with `diag`: the microphone's rate, frames, levels and such, for the server log only, never the sound), or just closes the socket to drop it (the close reason goes to the log and the calls table); the server pushes `{{"type": "partial", "text"}}` (the words so far), then one `{{"type": "final", "text"}}` (empty when nothing was heard) or `{{"type": "error", "error"}}`, and closes. 60 seconds of audio at most.
- The web app's own routes (`/`, `/live`, `/conversations` and so on) and `/assets/*`: see [Web pages and app settings](./web-and-app.md).

## Endpoints

Parameters: `name?` is optional; the parentheses give where it goes (query, path) and its type.

{tables}"""


def mcp_table() -> str:
    out = ["<!-- Generated by docs/gen-api.py from server/alldayrec/mcp_server.py (TOOL_LIST); do not edit by hand. -->", "",
           "| Tool | Description (as sent to the agent) | Arguments |", "|---|---|---|"]
    for t in mcp_server.TOOL_LIST:
        schema = t["inputSchema"]
        args = []
        for k, v in schema["properties"].items():
            kind = "/".join(v["enum"]) if "enum" in v else v.get("type", "")
            desc = f": {v['description']}" if v.get("description") else ""
            args.append(cell(f"`{k}{'' if k in schema.get('required', []) else '?'}` ({kind}){desc}"))
        write = "" if t["annotations"].get("readOnlyHint") else " (writes)"
        out.append(f"| `{t['name']}`{write} | {cell(t['description'])} | {'<br>'.join(args) or '—'} |")

    return "\n".join(out) + "\n"


if __name__ == "__main__":
    check = "--check" in sys.argv[1:]
    targets = [
        ("reference/api.md", ZH.format(tables=api_tables("（无说明）", "| 方法 | 说明 | 参数 |"))),
        ("en/reference/api.md", EN.format(tables=api_tables("(no docstring)", "| Method | Description | Parameters |"))),
        ("parts/mcp-tools.md", mcp_table()),
    ]
    if check:
        stale = [p for p, content in targets if not (DOCS / p).exists() or (DOCS / p).read_text() != content]
        if stale:
            print("stale generated docs:", ", ".join(stale), file=sys.stderr)
            sys.exit(1)
        print("docs ok:", ", ".join(p for p, _ in targets))
    else:
        for p, content in targets:
            (DOCS / p).parent.mkdir(parents=True, exist_ok=True)
            (DOCS / p).write_text(content)
        print("wrote", ", ".join(p for p, _ in targets))
