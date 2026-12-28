"""Remote MCP (/mcp): both protocol eras, the 2026 headers checked, every read tool answering in Markdown, a long
transcript paged by cursor, mark_todo doing what 完成 / 不对 does; over HTTP only with the instance token."""
import datetime as dt
import json
import tempfile
from pathlib import Path

import anyio

from alldayrec import core
from alldayrec import db
from alldayrec import mcp_server as m
from alldayrec import server

TODAY = dt.date.today().isoformat()
CID = "c20261001100000"


def fake():
    t = db.open_db(Path(tempfile.mkdtemp()) / "t.db")
    rows = [dict(id=f"r{i}", start=f"2026-10-01T10:{i // 60:02d}:{i % 60:02d}.000", end=f"2026-10-01T10:{i // 60:02d}:{i % 60:02d}.900",
                 speaker="老王" if i % 2 else "我", text=f"第 {i} 句" + "存储方案细节" * 10, source="phone") for i in range(400)]
    with db.tx() as c:
        db.insert_conversation(c, dict(id=CID, start="2026-10-01T10:00:00.000", end="2026-10-01T10:30:00.000", participants=["我", "老王"],
                                       speech_s=1200, sentences=len(rows), device="phone"))
        db.insert_conversation(c, dict(id="c20261001150000", start="2026-10-01T15:00:00.000", end="2026-10-01T15:05:00.000",
                                       participants=["我"], speech_s=60, sentences=1, device="phone"))
        db.insert_sentences(c, rows + [dict(id="x", start="2026-10-01T10:00:01.000", end="2026-10-01T10:00:02.000", speaker="我",
                                            text="另一台也录到了", source="LR-X1-567E")])
        db.put_summary({"conversation": CID, "status": "done", "prompt_version": 8, "title": "存储方案", "summary": "定了按小时存。",
                        "tags": ["存储"], "people": [{"who": "老王", "points": ["建议按小时存"]}],
                        "decisions": [{"text": "按小时存", "at": None}, {"text": "今天改", "at": "2026-10-01T10:05:01.000", "quote": "我今天改"}],
                        "todos": [{"owner": "我", "to": "老王", "text": "改存储", "due": "今天", "due_date": TODAY, "at": "2026-10-01T10:05:00.000",
                                   "quote": "第 300 句存储方案细节"}]}, c)
    return t


def rpc(method, **params):
    """A 2025 request (after initialize): no _meta, no mirrored headers."""
    status, out = m.handle({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, {})
    assert status == 200, (status, out)
    return out


def modern(method, headers=None, version="2026-07-28", **params):
    """A 2026-07-28 request: its version in _meta and mirrored in the headers."""
    h = {"mcp-protocol-version": version, "mcp-method": method, **({"mcp-name": params["name"]} if "name" in params else {})}
    return m.handle({"jsonrpc": "2.0", "id": 2, "method": method, "params": {**params, "_meta": {m.PV: version}}}, h if headers is None else headers)


def tool(tool_name, **args):
    r = rpc("tools/call", name=tool_name, arguments=args)["result"]
    return r["content"][0]["text"], r["isError"]


def test_protocol():
    fake()
    init = rpc("initialize", protocolVersion="2025-06-18")["result"]
    assert init["protocolVersion"] == "2025-06-18" and init["serverInfo"]["name"] == "alldayrec" and "tools" in init["capabilities"]
    assert rpc("initialize", protocolVersion="1999-01-01")["result"]["protocolVersion"] == "2025-11-25"
    assert m.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}, {}) == (202, None)
    assert rpc("nope")["error"]["code"] == -32601 and rpc("ping")["result"] == {"resultType": "complete"}
    assert m.handle([], {})[0] == 400 and m.handle({"jsonrpc": "2.0", "id": 1, "method": "x", "params": "x"}, {})[0] == 400

    status, d = modern("server/discover")
    r = d["result"]
    assert status == 200 and r["supportedVersions"][0] == "2026-07-28" and r["resultType"] == "complete" and r["ttlMs"] > 0 and r["cacheScope"]
    status, t = modern("tools/call", name="day", arguments={"date": "2026-10-01"})
    assert status == 200 and not t["result"]["isError"], t
    h = {"mcp-protocol-version": "2026-07-28", "mcp-method": "tools/call", "mcp-name": "due"}
    assert modern("tools/call", h, name="day", arguments={})[1]["error"]["code"] == -32020, "Mcp-Name differs from the body"
    assert modern("tools/list", {"mcp-protocol-version": "2026-07-28"})[0] == 400, "Mcp-Method missing"
    assert modern("tools/list", {"mcp-method": "tools/list"})[0] == 400, "MCP-Protocol-Version missing"
    status, e = m.handle({"jsonrpc": "2.0", "id": 3, "method": "tools/list"}, {"mcp-protocol-version": "2026-07-28", "mcp-method": "tools/list"})
    assert status == 400 and e["error"]["code"] == -32020, "a 2026 header with no _meta"
    assert modern("tools/call", {**h, "mcp-name": "=?base64?ZGF5?="}, name="day", arguments={"date": "2026-10-01"})[0] == 200, "base64 name"
    assert modern("tools/call", {**h, "mcp-name": "=?base64?%%%?="}, name="day", arguments={})[0] == 400
    status, e = modern("tools/list", version="2099-01-01")
    assert status == 400 and e["error"]["code"] == -32022 and e["error"]["data"] == {"supported": list(m.VERSIONS), "requested": "2099-01-01"}
    assert modern("nope")[0] == 404 and modern("ping")[0] == 404 and modern("initialize")[0] == 404

    status, ls = modern("tools/list")
    tools = {t["name"]: t for t in ls["result"]["tools"]}
    assert len(tools) == 14 and ls["result"]["cacheScope"] == "public" and ls["result"]["ttlMs"] > 0
    assert all(t["annotations"]["readOnlyHint"] for n, t in tools.items() if n != "mark_todo") and not tools["mark_todo"]["annotations"]["readOnlyHint"]
    assert all(t["name"].isascii() and t["inputSchema"]["type"] == "object" for t in tools.values())
    assert rpc("tools/call", name="ask", arguments={})["error"]["code"] == -32602 and rpc("tools/call", name="day", arguments="x")["error"]["code"] == -32602


def test_tools_and_paging():
    fake()
    text, bad = tool("day", date="2026-10-01")
    assert not bad and "共 2 段\n" in text and f"`{CID}` 10-01 10:00-10:30 我、老王 **存储方案**" in text and "待办：改存储" in text, text
    assert tool("day", date="10-01") == ("date 要写成 YYYY-MM-DD，不是 '10-01'", True)
    assert "2026-10：1 天有对话，共 2 段，说话 21 分钟" in tool("calendar")[0]
    assert "10-01 2 段，说话 21 分钟" in tool("calendar", month="2026-10")[0]
    assert tool("calendar", month="10")[1]
    assert CID in tool("search", q="按小时")[0] and "搜到 0 段" in tool("search", q="按小时", before="2026-10-01")[0]
    assert "搜到 1 段（只列了最新的 1 段；更早的：before 设成 2026-10-01T15:00 再搜）" in tool("search", limit=0)[0], "limit at least 1"
    one, _ = tool("conversation", id=CID)
    assert "## 老王\n- 建议按小时存" in one and "[我 → 老王] 改存储（今天）  原话 10:05：第 300 句存储方案细节" in one and "原文 400 句" in one, one
    assert tool("conversation", id="c1")[1] and tool("transcript", id="c1")[1]
    assert "老王 12" not in tool("names")[0] and "老王 1" in tool("names")[0]
    assert "- 10-01 10:00 [我 → 老王] 改存储（今天）" in tool("todos", after="2026-10-01", before="2026-10-02")[0]
    assert "我答应 TA 的\n- 改存储（今天）" in tool("person", name="老王")[0] and tool("person", name="没这人")[1]
    assert "另一台也录到了" in tool("grep", q="另一台")[0] and "找到 0 句" in tool("grep", q="另一台", after="2026-10-02")[0]
    # grep and conversation also give their evidence: the sentence (id, time to the second, speaker) and its words
    ev = rpc("tools/call", name="grep", arguments={"q": "另一台"})["result"]["structuredContent"]["evidence"]
    assert ev == [{"conversation": None, "sentence": "x", "at": "2026-10-01T10:00:01", "speaker": "我", "quote": "另一台也录到了"}], ev
    ev = rpc("tools/call", name="conversation", arguments={"id": CID})["result"]["structuredContent"]["evidence"]
    # a quote not said in the sentence it cites (r301 is 「第 301 句…」) gets no sentence
    assert ev == [{"conversation": CID, "sentence": "r300", "at": "2026-10-01T10:05:00", "speaker": "我", "quote": "第 300 句存储方案细节", "kind": "todo", "text": "改存储"},
                  {"conversation": CID, "sentence": None, "at": None, "speaker": None, "quote": "", "kind": "decision", "text": "按小时存"},
                  {"conversation": CID, "sentence": None, "at": None, "speaker": None, "quote": "我今天改", "kind": "decision", "text": "今天改"}], ev
    assert "structuredContent" not in rpc("tools/call", name="day", arguments={"date": "2026-10-01"})["result"]
    schemas = {t["name"]: t.get("outputSchema") for t in m.TOOL_LIST}
    assert schemas["conversation"] == m.EVIDENCE and schemas["grep"] == m.GREP_EVIDENCE and not schemas["day"]
    assert "windows" not in schemas["conversation"]["properties"] and "windows" in schemas["grep"]["properties"]
    assert all("搜不到不代表没说过" in t["description"] or "找不到不代表没说过" in t["description"] for t in m.TOOL_LIST if t["name"] in ("search", "grep"))
    at, _ = tool("transcript_at", date="2026-10-01", start="10:00", end="10:00")
    assert "## phone" in at and "## LR-X1-567E" in at and "原文 61 句" in at, at[:200]
    assert tool("transcript_at", date="2026-10-01", start="10", end="11")[1] and tool("day")[1], "missing / malformed arguments"
    assert tool("transcript_at", date="2026-10-01", start="10:00", end="1100") == ("start、end 要写成 HH:MM，不是 '1100'", True)

    page1, _ = tool("transcript", id=CID)
    assert len(page1) <= m.PAGE + 60 and page1.endswith("下一页：参数不变，加 cursor=\"2\"）") and "[10:00:00] 我: 第 0 句" in page1
    pages, cursor = [page1], "2"
    while cursor:
        text, bad = tool("transcript", id=CID, cursor=cursor)
        assert not bad and len(text) <= m.PAGE + 60
        pages.append(text)
        cursor = str(int(cursor) + 1) if "下一页" in text else ""
    assert pages[-1].endswith("（第 5/5 页，完）") and len(pages) == 5 and all(f"第 {i} 句" in "".join(pages) for i in range(400))
    assert tool("transcript", id=CID, cursor="9")[1] and tool("transcript", id=CID, cursor="x")[1]
    assert m.paged("a" * 20000).count("a") == m.PAGE, "a line longer than a page is cut"
    assert m.paged("短") == "短"


def test_mark_todo():
    fake()
    assert "改存储" in tool("due")[0]
    assert tool("mark_todo", id=CID, text="编的", mark="done")[1] and tool("mark_todo", id=CID, text="改存储", mark="maybe")[1]
    assert tool("mark_todo", id=CID, text="改存储", mark="done") == ("好了，「改存储」标成了完成", False)
    assert list(db.closed_todos().values()) == ["done"] and db.due_todos(TODAY) == [], "the web page's 完成"
    assert tool("mark_todo", id=CID, text="改存储", mark="wrong") == ("这条待办已经标记过了", False) and list(db.closed_todos().values()) == ["done"]
    assert "（已标记）" in tool("conversation", id=CID)[0] and "到期、还没标记的待办 0 条" in tool("due")[0]


def post(body, headers: dict[str, str], method="POST") -> tuple[int, dict | None]:
    """Through the app as an agent calls it, auth middleware included."""
    out, raw = [], json.dumps(body).encode()

    async def receive():
        return {"type": "http.request", "body": raw, "more_body": False}

    async def send(x):
        out.append(x)
    anyio.run(server.app, {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method, "scheme": "http",
                            "path": "/mcp", "raw_path": b"/mcp", "query_string": b"", "root_path": "",
                            "headers": [(k.lower().encode(), v.encode()) for k, v in {"host": "live.test", **headers}.items()],
                            "client": ("127.0.0.1", 1), "server": ("test", 80)}, receive, send)
    status = next(x for x in out if x["type"] == "http.response.start")["status"]
    body = b"".join(x.get("body", b"") for x in out)
    return status, json.loads(body) if body.startswith(b"{") else None


def test_http_token(monkeypatch):
    t = fake()
    t.token = "s3cret"
    monkeypatch.setattr(core, "TENANTS", [t])
    call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "due", "arguments": {}}}
    assert post(call, {})[0] == 401, "no token"
    assert post(call, {"Authorization": "Bearer wrong"})[0] == 401
    status, r = post(call, {"Authorization": "Bearer s3cret"})
    assert status == 200 and "改存储" in r["result"]["content"][0]["text"], r
    assert post({"jsonrpc": "2.0", "method": "notifications/initialized"}, {"Authorization": "Bearer s3cret"}) == (202, None)
    assert post(call, {"Authorization": "Bearer s3cret", "Origin": "https://evil.example"})[0] == 403
    assert post(call, {"Authorization": "Bearer s3cret", "Origin": "https://live.test"})[0] == 200, "a page of this host"
    assert post(call, {"Authorization": "Bearer s3cret"}, "GET")[0] == 405 and post(call, {"Authorization": "Bearer s3cret"}, "DELETE")[0] == 405
    assert post(call, {"Authorization": "Bearer s3cret"}, "GET")[0] == 405
    assert post(call, {}, "GET")[0] == 401


def test_non_object_meta_is_invalid_request():
    for value in (None, False, 0, "", "x", [], ["x"]):
        for method in ("initialize", "tools/list", "tools/call"):
            body = {"jsonrpc": "2.0", "id": 9, "method": method, "params": {"_meta": value}}
            status, out = m.handle(body, {})
            assert status == 400 and out["id"] == 9 and out["error"]["code"] == -32600
            body.pop("id")
            assert m.handle(body, {})[0] == 400


def test_mcp_search_direct_db_and_variants(tmp_path, monkeypatch):
    """MCP search calls db.search() directly (never ask.t_search), supports case-insensitive English,
    multi-word AND, local_terms variants, exact, and sort."""
    from alldayrec import ask, local_terms

    db.open_db(tmp_path / "mcp_search.db")
    monkeypatch.setattr(ask, "t_search", lambda *a, **k: (_ for _ in ()).throw(AssertionError("must not call ask.t_search")))
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")

    with db.tx() as c:
        db.insert_conversation(c, dict(id="c1", start="2026-10-01T10:00:00.000", end="2026-10-01T10:10:00.000",
                                       participants=["我"], speech_s=60, sentences=3, device="phone"))
        db.insert_conversation(c, dict(id="c2", start="2026-10-02T10:00:00.000", end="2026-10-02T10:10:00.000",
                                       participants=["我"], speech_s=60, sentences=2, device="phone"))
        db.insert_sentences(c, [
            dict(id="s1", start="2026-10-01T10:01:00.000", end="2026-10-01T10:01:05.000",
                 speaker="我", text="我们在调试 SQLite 的蓝牙断连问题", source="phone"),
            dict(id="s2", start="2026-10-01T10:02:00.000", end="2026-10-01T10:02:05.000",
                 speaker="我", text="部署了 mydockerapp 服务", source="phone"),
            dict(id="s3", start="2026-10-02T10:01:00.000", end="2026-10-02T10:01:05.000",
                 speaker="我", text="AllDayRec 的新版本已经准备好了", source="phone"),
        ])
        db.put_summary({"conversation": "c1", "status": "done", "title": "排查记录", "summary": "查数据库"}, c)
        db.put_summary({"conversation": "c2", "status": "done", "title": "发布准备", "summary": "版本整理"}, c)

    assert local_terms.enabled()
    text, bad = tool("search", q="sqlite 蓝牙")
    assert not bad and "c1" in text and "c2" not in text and "命中：[10:01:00]" in text, text
    # local_terms variant matching
    text_lt, bad = tool("search", q="all-day-rec")
    assert not bad and "c2" in text_lt, text_lt
    # exact=True finds mid-word ASCII substring
    assert "c1" not in tool("search", q="docker")[0]
    assert "c1" in tool("search", q="docker", exact=True)[0]
    # relevance sort accepted and bad sort rejected
    assert not tool("search", q="sqlite", sort="relevance")[1]
    assert tool("search", q="sqlite", sort="invalid")[1]


def test_mcp_grep_around_exact_windows_and_media_view(tmp_path, monkeypatch):
    """MCP grep calls db.search_sentences() + db.context_window() directly (never ask.t_grep),
    supports around (0-10), exact, local_terms, structuredContent.evidence + windows, and media_view."""
    from alldayrec import ask

    t = db.open_db(tmp_path / "mcp_grep.db")
    t.media_view = True
    monkeypatch.setattr(ask, "t_grep", lambda *a, **k: (_ for _ in ()).throw(AssertionError("must not call ask.t_grep")))
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")

    with db.tx() as c:
        db.insert_conversation(c, dict(id="c1", start="2026-10-01T10:00:00.000", end="2026-10-01T10:05:00.000",
                                       participants=["我", "老王"], speech_s=120, sentences=7, device="phone"))
        rows = [
            dict(id=f"g{i}", start=f"2026-10-01T10:00:{i * 5:02d}.000", end=f"2026-10-01T10:00:{i * 5 + 3:02d}.000",
                 speaker="老王" if i % 2 else "我",
                 text=("关键句 SQLite 蓝牙 排查" if i == 3 else f"第{i}句背景上下文"),
                 source="phone")
            for i in range(7)
        ]
        rows.append(dict(id="g_sub", start="2026-10-01T10:01:00.000", end="2026-10-01T10:01:03.000",
                         speaker="我", text="容器跑在 mydockerapp 上面", source="phone"))
        rows.append(dict(id="g_lt", start="2026-10-01T10:02:00.000", end="2026-10-01T10:02:03.000",
                         speaker="我", text="AllDayRec 今天要测试", source="phone"))
        db.insert_sentences(c, rows)
        db.put_summary({
            "conversation": "c1", "status": "done", "title": "测试",
            "media_spans": [{"from": rows[2]["start"], "to": rows[2]["start"]}],
            "broadcast_spans": [{"from": rows[4]["start"], "to": rows[4]["start"]}],
        }, c)

    res = rpc("tools/call", name="grep", arguments={"q": "sqlite 蓝牙"})["result"]
    assert not res["isError"]
    text = res["content"][0]["text"]
    # Default around=2 includes g1, g2 (外放), > g3 (hit), g4 (广播), g5; excludes g0 and g6
    assert "第1句背景上下文" in text and "第5句背景上下文" in text
    assert "第0句背景上下文" not in text and "第6句背景上下文" not in text
    assert "> [10:00:15] 老王: 关键句 SQLite 蓝牙 排查" in text
    assert "我（外放）: 第2句背景上下文" in text and "我（广播）: 第4句背景上下文" in text
    sc = res["structuredContent"]
    assert sc["evidence"] == [{"conversation": "c1", "sentence": "g3", "at": "2026-10-01T10:00:15", "speaker": "老王", "quote": "关键句 SQLite 蓝牙 排查"}]
    assert len(sc["windows"]) == 1 and [w["sentence"] for w in sc["windows"][0]] == ["g1", "g2", "g3", "g4", "g5"]
    assert [w["hit"] for w in sc["windows"][0]] == [False, False, True, False, False]
    assert sc["windows"][0][1]["media"] == "media" and sc["windows"][0][3]["media"] == "broadcast"

    # around=0 returns only hit line without neighbors
    res0 = rpc("tools/call", name="grep", arguments={"q": "sqlite 蓝牙", "around": 0})["result"]
    assert "第1句背景上下文" not in res0["content"][0]["text"] and "关键句 SQLite 蓝牙 排查" in res0["content"][0]["text"]
    assert [w["sentence"] for w in res0["structuredContent"]["windows"][0]] == ["g3"]

    # exact=True finds mid-word substring; local_terms works in default mode
    assert "找到 0 句" in tool("grep", q="docker")[0]
    assert "mydockerapp" in tool("grep", q="docker", exact=True)[0]
    assert "AllDayRec" in tool("grep", q="all-day-rec")[0]


def test_mcp_transcript_at_seconds_around_s_device_and_media_view(tmp_path):
    """transcript_at supports HH:MM:SS, around_s, device filter, and per-conversation media_view marks."""
    t = db.open_db(tmp_path / "mcp_at.db")
    t.media_view = True
    with db.tx() as c:
        db.insert_conversation(c, dict(id="ca", start="2026-10-01T10:00:00.000", end="2026-10-01T10:00:20.000",
                                       participants=["S1"], speech_s=20, sentences=2, device="phone"))
        db.insert_conversation(c, dict(id="cb", start="2026-10-01T10:00:25.000", end="2026-10-01T10:00:50.000",
                                       participants=["S1"], speech_s=20, sentences=2, device="phone"))
        db.insert_sentences(c, [
            dict(id="a1", start="2026-10-01T10:00:05.000", end="2026-10-01T10:00:08.000", speaker="S1", text="外放节目", source="phone"),
            dict(id="a2", start="2026-10-01T10:00:15.000", end="2026-10-01T10:00:18.000", speaker="S1", text="现场对话A", source="phone"),
            dict(id="b1", start="2026-10-01T10:00:30.000", end="2026-10-01T10:00:33.000", speaker="S1", text="地铁广播", source="phone"),
            dict(id="b2", start="2026-10-01T10:00:45.000", end="2026-10-01T10:00:48.000", speaker="S1", text="现场对话B", source="phone"),
            dict(id="o1", start="2026-10-01T10:00:16.000", end="2026-10-01T10:00:19.000", speaker="我", text="另一设备内容", source="rec-2"),
        ])
        db.put_summary({"conversation": "ca", "status": "done", "media_spans": [{"from": "2026-10-01T10:00:05.000", "to": "2026-10-01T10:00:05.000"}], "broadcast_spans": []}, c)
        db.put_summary({"conversation": "cb", "status": "done", "media_spans": [], "broadcast_spans": [{"from": "2026-10-01T10:00:30.000", "to": "2026-10-01T10:00:30.000"}]}, c)

    # Second-level HH:MM:SS range across two conversations with media_view
    txt, bad = tool("transcript_at", date="2026-10-01", start="10:00:05", end="10:00:35")
    assert not bad
    assert "S1（外放）: 外放节目" in txt and "S1: 现场对话A" in txt and "S1（广播）: 地铁广播" in txt
    assert "现场对话B" not in txt and "## phone" in txt and "## rec-2" in txt

    # device filter restricts to one device
    txt_dev, bad = tool("transcript_at", date="2026-10-01", start="10:00:05", end="10:00:35", device="phone")
    assert not bad and "另一设备内容" not in txt_dev and "## rec-2" not in txt_dev and "S1（外放）: 外放节目" in txt_dev

    # around_s without end, centered on HH:MM:SS
    txt_win, bad = tool("transcript_at", date="2026-10-01", start="10:00:20", around_s=15, device="phone")
    assert not bad and "S1（外放）: 外放节目" in txt_win and "S1: 现场对话A" in txt_win and "S1（广播）: 地铁广播" in txt_win and "现场对话B" not in txt_win

    # media_view off -> no （外放）/（广播） marks
    t.media_view = False
    txt_off, bad = tool("transcript_at", date="2026-10-01", start="10:00:05", end="10:00:35", device="phone")
    assert not bad and "（外放）" not in txt_off and "（广播）" not in txt_off and "外放节目" in txt_off

    # Missing both end and around_s -> error; negative around_s -> error
    assert tool("transcript_at", date="2026-10-01", start="10:00:05")[1]
    assert tool("transcript_at", date="2026-10-01", start="10:00:05", around_s=-1)[1]

    # Tool descriptions cover bigram, case-insensitivity, multi-word AND, local_terms, non-substring default, sound sort note
    tools = {x["name"]: x for x in m.tool_list(True)}
    for name in ("search", "grep"):
        desc = tools[name]["description"]
        assert "二元组" in desc and "大小写" in desc and "AND" in desc and "local_terms" in desc
    assert "不再是字面子串" in tools["grep"]["description"] and "exact=true" in tools["grep"]["description"]
    assert "HH:MM:SS" in tools["transcript_at"]["description"] and "media_view" in tools["transcript_at"]["description"]
    # When sound is enabled, search tool schema documents that sound forces chronological order
    raw_search = next(x for x in m.TOOL_LIST if x["name"] == "search")
    assert "sort=relevance" in raw_search["inputSchema"]["properties"]["sound"]["description"]
