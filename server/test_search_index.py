"""FTS5 bigram index, shared search APIs, resumable backfill, ghost-row prevention, and SQLite <3.43 fallback."""
import datetime as dt
import json
import logging
import sqlite3

import anyio
import pytest
from fastapi import HTTPException, Response

from alldayrec import ask, db, late_merge, mcp_server, routes_api, search_index, sound_events


def _add_conv(
    cid: str,
    start: str,
    end: str,
    rows: list[tuple[str, str, str]],
    *,
    device: str = "mic",
    participants: list[str] | None = None,
    summary: dict | None = None,
):
    with db.tx() as c:
        db.insert_conversation(
            c,
            {
                "id": cid,
                "start": start,
                "end": end,
                "participants": participants or ["我", "Alice"],
                "sentences": len(rows),
                "speech_s": 120.0,
                "device": device,
            },
        )
        db.insert_sentences(
            c,
            [
                {
                    "id": f"{cid}-{i}",
                    "start": st,
                    "end": st,
                    "speaker": spk,
                    "text": text,
                    "source": device,
                }
                for i, (st, spk, text) in enumerate(rows)
            ],
        )
        if summary is not None:
            db.put_summary({"conversation": cid, "status": "done", **summary}, c)


def test_tokenizer_rules():
    # NFKC + lowercase + CJK bigrams (single char kept) + ASCII/digits + hyphen/underscore split+join
    assert search_index.tokenize_list("语音识别") == ["语音", "音识", "识别"]
    assert search_index.tokenize_list("声纹") == ["声纹"]
    assert search_index.tokenize_list("我") == ["我"]
    assert search_index.tokenize_list("USB-C 接口") == ["usb", "c", "usbc", "接口"]
    assert search_index.tokenize_list("my_docker_app") == ["my", "docker", "app", "mydockerapp"]
    assert search_index.tokenize_list("Docker部署") == ["docker", "部署"]
    assert search_index.tokenize_list("Ｄｏｃｋｅｒ２") == ["docker2"]
    assert search_index.tokenize_list("ÄPFEL") == ["äpfel"]


def test_six_non_typo_query_classes_and_strict_zero_fp(tmp_path, monkeypatch):
    """All 6 non-typo query classes achieve 100% recall with 0 false positives in strict mode."""
    monkeypatch.setenv("LOCAL_TERMS_TENANTS", "local")
    db.open_db(tmp_path / "recall.db")

    # 1) 2-char CJK
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "今天测了一下声纹聚类和蓝牙重连"),
        ("2026-12-01T10:02:00", "Alice", "散热片温度降了五度"),
    ])
    # 2) 3+ char CJK / domain OOV
    _add_conv("c2", "2026-12-02T10:00:00", "2026-12-02T10:05:00", [
        ("2026-12-02T10:01:00", "我", "全天录的录音豆外壳需要开钢网和沉板口"),
        ("2026-12-02T10:02:00", "Alice", "语音识别延迟很低"),
    ])
    # 3) English case + prefix + PR #512 local_terms
    _add_conv("c3", "2026-12-03T10:00:00", "2026-12-03T10:05:00", [
        ("2026-12-03T10:01:00", "我", "在 SQLite 和 GitHub 上查了 Dockerfile 配置"),
        ("2026-12-03T10:02:00", "Alice", "用 all day rec 录了一整天，接 USB-C 充电"),
    ])
    # 4) Mixed CJK + ASCII with and without spaces
    _add_conv("c4", "2026-12-04T10:00:00", "2026-12-04T10:05:00", [
        ("2026-12-04T10:01:00", "我", "Docker部署脚本跑通了"),
        ("2026-12-04T10:02:00", "Alice", "Python 异步任务也没问题"),
    ])
    # 5) Multi-word space AND co-occurrence
    _add_conv("c5", "2026-12-05T10:00:00", "2026-12-05T10:05:00", [
        ("2026-12-05T10:01:00", "我", "刚才蓝牙突然断连了两次"),
        ("2026-12-05T10:02:00", "Alice", "重启固件之后恢复了"),
    ])
    # 6) Summary topics + distractor
    _add_conv(
        "c6",
        "2026-12-06T10:00:00",
        "2026-12-06T10:05:00",
        [("2026-12-06T10:01:00", "我", "今天天气很好，中午吃了面条")],
        summary={"title": "日常闲聊", "topics": [{"title": "反向代理排查", "points": ["Nginx 转发超时"]}]},
    )

    cases = [
        # (query, expected conv ids)
        ("声纹", {"c1"}),
        ("散热", {"c1"}),
        ("全天录", {"c2"}),
        ("录音豆", {"c2"}),
        ("沉板口", {"c2"}),
        ("开钢网", {"c2"}),
        ("语音识别", {"c2"}),
        ("sqlite", {"c3"}),
        ("github", {"c3"}),
        ("docker", {"c3", "c4"}),  # prefix matches Dockerfile in c3 and Docker部署 in c4
        ("AllDayRec", {"c3"}),  # PR #512 local_terms expansion
        ("usbc", {"c3"}),
        ("usb-c", {"c3"}),
        ("Docker 部署", {"c4"}),
        ("Docker部署", {"c4"}),
        ("蓝牙 断连", {"c5"}),
        ("反向代理", {"c6"}),  # L1 summary topics match
        ("南极科考", set()),  # zero-hit strict
    ]
    for q, want in cases:
        got = {c["id"] for c in db.search(q=q, local=True, fuzzy=False)}
        assert got == want, f"q={q!r}: got {got}, want {want}"

    # Verify strict search_sentences precision & fields
    hits = db.search_sentences("蓝牙 断连", local=True)
    assert len(hits) == 1
    h = hits[0]
    assert h["conv_id"] == "c5"
    assert h["match_kind"] == "fts"
    assert h["fuzzy"] is False
    assert isinstance(h["rowid"], int) and isinstance(h["score"], float) and h["score"] < 0
    assert h["speaker"] == "我" and h["source"] == "mic"


def test_instr_fallbacks_single_char_symbols_quoted_and_exact(tmp_path):
    db.open_db(tmp_path / "fallback.db")
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "这段代码用 C++ 写的，圆周率 3.14"),
        ("2026-12-01T10:02:00", "我", "容器镜像名字叫 mydockerapp"),
        ("2026-12-01T10:03:00", "我", "下午去买车票"),
        ("2026-12-01T10:04:00", "我", "蓝牙 断连 要排查"),
    ])
    _add_conv("c2", "2026-12-02T10:00:00", "2026-12-02T10:05:00", [
        ("2026-12-02T10:01:00", "我", "只是普通 C 语言，3月14日开会"),
        ("2026-12-02T10:02:00", "我", "蓝牙今天一直没断连"),
    ])

    # Symbols route to instr with 0 false positives
    assert [c["id"] for c in db.search(q="C++")] == ["c1"]
    assert [c["id"] for c in db.search(q="3.14")] == ["c1"]
    # Single CJK char inside a compound word routes to instr
    assert [c["id"] for c in db.search(q="车")] == ["c1"]
    assert db.search_sentences("车")[0]["match_kind"] == "instr"
    # Mid-word substring requires exact=True
    assert db.search(q="docker") == []
    assert [c["id"] for c in db.search(q="docker", exact=True)] == ["c1"]
    assert db.search_sentences("docker", exact=True)[0]["match_kind"] == "instr"
    # Quoted literal matches contiguous space only; unquoted space matches both via AND
    assert {c["id"] for c in db.search(q="蓝牙 断连")} == {"c1", "c2"}
    assert [c["id"] for c in db.search(q='"蓝牙 断连"')] == ["c1"]


def test_fuzzy_soft_recall_only_on_strict_zero_hits(tmp_path):
    db.open_db(tmp_path / "fuzzy.db")
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "今天调了回流汗的温度曲线"),  # 1-char ASR typo for 回流焊
    ])

    # Strict-only returns 0
    assert db.search(q="回流焊", fuzzy=False) == []
    assert db.search_sentences("回流焊", fuzzy=False) == []

    # Soft recall catches the typo and marks fuzzy=True
    res = db.search(q="回流焊")
    assert len(res) == 1 and res[0]["id"] == "c1"
    assert res[0]["fuzzy"] is True
    assert len(res[0]["hits"]) == 1
    assert res[0]["hits"][0]["fuzzy"] is True
    spans = res[0]["hits"][0]["spans"]
    assert spans and res[0]["hits"][0]["text"][spans[0][0]:spans[0][1]] == "回流"

    sh = db.search_sentences("回流焊")
    assert len(sh) == 1 and sh[0]["fuzzy"] is True and sh[0]["match_kind"] == "fuzzy"

    # Once a strict hit exists, fuzzy is NOT triggered
    _add_conv("c2", "2026-12-02T10:00:00", "2026-12-02T10:05:00", [
        ("2026-12-02T10:01:00", "我", "标准回流焊温度"),
    ])
    strict_res = db.search(q="回流焊")
    assert [c["id"] for c in strict_res] == ["c2"]
    assert not strict_res[0].get("fuzzy")

    # 2-char typo has no soft recall
    assert db.search(q="声文") == []


def test_bm25_time_decay_top2_hits_and_api_sort(tmp_path):
    db.open_db(tmp_path / "rank.db")
    now = dt.datetime.now().replace(microsecond=0)
    old_t = (now - dt.timedelta(days=120)).isoformat()
    old_e = (now - dt.timedelta(days=120) + dt.timedelta(minutes=5)).isoformat()
    mid_t = (now - dt.timedelta(days=10)).isoformat()
    mid_e = (now - dt.timedelta(days=10) + dt.timedelta(minutes=5)).isoformat()
    new_t = (now - dt.timedelta(hours=1)).isoformat()
    new_e = (now - dt.timedelta(minutes=55)).isoformat()

    # Old conversation with dense mentions + title match
    _add_conv(
        "c_old_dense",
        old_t,
        old_e,
        [
            (old_t, "我", "声纹 声纹 声纹 算法评审第一句"),
            ((now - dt.timedelta(days=120) + dt.timedelta(seconds=10)).isoformat(), "Alice", "声纹 声纹 模型训练第二句"),
            ((now - dt.timedelta(days=120) + dt.timedelta(seconds=20)).isoformat(), "我", "声纹第三句"),
        ],
        summary={"title": "声纹模型深度评审", "summary": "讨论声纹特征提取"},
    )
    # Mid conversation with 1 sentence
    _add_conv("c_mid", mid_t, mid_e, [(mid_t, "我", "顺便提了一句声纹测试")])
    # Newest conversation with 1 sentence
    _add_conv("c_new", new_t, new_e, [(new_t, "我", "今天看了一眼声纹结果")])

    # Relevance sort puts dense + title match first, and caps hits to Top-2 with highlight spans
    rel = anyio.run(lambda: routes_api.search(Response(), q="声纹"))
    assert rel[0]["id"] == "c_old_dense"
    assert len(rel[0]["hits"]) == 2
    for h in rel[0]["hits"]:
        assert h["spans"], h
        a, b = h["spans"][0]
        assert h["text"][a:b] == "声纹"

    # Time sort puts newest first
    by_time = anyio.run(lambda: routes_api.search(Response(), q="声纹", sort="time"))
    assert [c["id"] for c in by_time] == ["c_new", "c_mid", "c_old_dense"]

    # Empty q has no hits key and keeps exact chronological order
    empty_q = anyio.run(lambda: routes_api.search(Response(), q=""))
    assert [c["id"] for c in empty_q] == ["c_new", "c_mid", "c_old_dense"]
    assert all("hits" not in c for c in empty_q)

    # Invalid sort returns 400
    with pytest.raises(HTTPException) as exc:
        anyio.run(lambda: routes_api.search(Response(), q="声纹", sort="bogus"))
    assert exc.value.status_code == 400


def _assert_zero_ghost_rows(c: sqlite3.Connection):
    """Every rowid returned by sentences_fts and summaries_fts must exist in its base table."""
    s_live = {r[0] for r in c.execute("SELECT rowid FROM sentences").fetchall()}
    sum_live = {r[0] for r in c.execute("SELECT rowid FROM summaries").fetchall()}
    # Probe all terms that ever existed via FTS5 queries
    for term in ("原始报文", "替换内容", "旧版标题", "新版方案", "源头旧题", "目标新题", "被删摘要", "迟到片段"):
        expr = search_index.compile_query(c, term).fts_strict
        s_rids = {r[0] for r in c.execute("SELECT rowid FROM sentences_fts WHERE sentences_fts MATCH ?", (expr,)).fetchall()}
        assert s_rids <= s_live, f"ghost sentence rowids for {term}: {s_rids - s_live}"
        m_rids = {r[0] for r in c.execute("SELECT rowid FROM summaries_fts WHERE summaries_fts MATCH ?", (expr,)).fetchall()}
        assert m_rids <= sum_live, f"ghost summary rowids for {term}: {m_rids - sum_live}"


def _exercise_lifecycle_zero_ghosts(tmp_path):
    db.open_db(tmp_path / "lifecycle.db")
    c = db.conn()

    # 1) replace_sentences removes old FTS rows and indexes new ones.
    # Place surrounding anchor sentences so deleting the middle row cannot be masked by SQLite rowid reuse!
    _add_conv("c0", "2026-12-01T09:00:00", "2026-12-01T09:05:00", [
        ("2026-12-01T09:01:00", "我", "前置占位内容"),
    ])
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "这是一条原始报文内容"),
        ("2026-12-01T10:04:00", "我", "后置占位内容"),
    ], summary={"title": "旧版标题记录"})
    old_rid = c.execute("SELECT rowid FROM sentences WHERE id = 'c1-0'").fetchone()[0]
    assert [x["id"] for x in db.search(q="原始报文")] == ["c1"]
    with db.tx() as t:
        new_rids = db.replace_sentences(
            t,
            "2026-12-01T10:00:00",
            "2026-12-01T10:03:00",
            [{"id": "c1-new", "start": "2026-12-01T10:01:00", "end": "2026-12-01T10:01:05", "speaker": "我", "text": "这是一条替换内容记录", "source": "mic"}],
            "mic",
        )
    assert new_rids[0] != old_rid, "new sentence must get a fresh rowid so delete_sentences is actually exercised"
    assert db.search(q="原始报文") == []
    assert db.search(q="原始报文", fuzzy=False) == []
    assert [x["id"] for x in db.search(q="替换内容")] == ["c1"]
    _assert_zero_ghost_rows(c)

    # 2) Repeated put_summary (regenerating summary creates a new rowid; old FTS row must be deleted!)
    rid1 = c.execute("SELECT rowid FROM summaries WHERE conversation = 'c1'").fetchone()[0]
    db.put_summary({"conversation": "c1", "status": "done", "title": "新版方案说明", "summary": "更新后的摘要"})
    rid2 = c.execute("SELECT rowid FROM summaries WHERE conversation = 'c1'").fetchone()[0]
    assert rid2 != rid1
    assert db.search(q="旧版标题") == []
    assert db.search(q="旧版标题", fuzzy=False) == []
    assert [x["id"] for x in db.search(q="新版方案")] == ["c1"]
    _assert_zero_ghost_rows(c)

    # 3) delete_summary removes both base row and summaries_fts row
    _add_conv("c_del", "2026-12-02T10:00:00", "2026-12-02T10:05:00", [
        ("2026-12-02T10:01:00", "我", "普通内容"),
    ], summary={"title": "被删摘要记录"})
    assert [x["id"] for x in db.search(q="被删摘要", fuzzy=False)] == ["c_del"]
    db.delete_summary("c_del")
    assert db.search(q="被删摘要", fuzzy=False) == []
    _assert_zero_ghost_rows(c)

    # 4) late_merge.merge removes merged-away conversation's summary from summaries_fts (zero ghost rows)
    _add_conv("c_early", "2026-12-03T10:00:00", "2026-12-03T10:02:00", [
        ("2026-12-03T10:01:00", "我", "目标新题之前的话"),
    ], summary={"title": "目标新题说明"})
    _add_conv("c_later", "2026-12-03T10:02:30", "2026-12-03T10:05:00", [
        ("2026-12-03T10:03:00", "我", "迟到片段的话"),
    ], summary={"title": "源头旧题记录"})
    with db.tx() as t:
        late_merge.merge(t, db.conversation("c_early"), db.conversation("c_later"), {})
    assert db.search(q="源头旧题") == []
    assert db.search(q="源头旧题", fuzzy=False) == []
    assert [x["id"] for x in db.search(q="目标新题")] == ["c_early"]
    _assert_zero_ghost_rows(c)


@pytest.mark.skipif(sqlite3.sqlite_version_info < (3, 43, 0), reason="requires SQLite >= 3.43")
def test_zero_ghost_rows_contentless(tmp_path):
    assert search_index.supports_contentless_delete() is True
    _exercise_lifecycle_zero_ghosts(tmp_path)
    ddl = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'sentences_fts'").fetchone()[0]
    assert "contentless_delete=1" in ddl
    assert db.kv("fts_mode") == search_index.MODE_CONTENTLESS


def test_sqlite_under_343_degradation_path(tmp_path, monkeypatch):
    """Simulate SQLite < 3.43: automatically falls back to standard content-storing FTS5 tables."""
    monkeypatch.setattr(search_index, "_sqlite_version_info", lambda: (3, 40, 1))
    assert search_index.supports_contentless_delete() is False
    _exercise_lifecycle_zero_ghosts(tmp_path)
    ddl_s = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'sentences_fts'").fetchone()[0]
    ddl_m = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'summaries_fts'").fetchone()[0]
    assert "contentless_delete" not in ddl_s and "content=''" not in ddl_s
    assert "contentless_delete" not in ddl_m and "content=''" not in ddl_m
    assert db.kv("fts_mode") == search_index.MODE_CONTENT


@pytest.mark.skipif(sqlite3.sqlite_version_info < (3, 43, 0), reason="requires SQLite >= 3.43")
def test_cross_sqlite_version_rebuild_and_log(tmp_path, monkeypatch, caplog):
    """Opening a contentless_delete DB on SQLite < 3.43 rebuilds to content-storing + triggers re-backfill;
    re-opening a content-storing DB on SQLite >= 3.43 keeps it intact and logs an informational notice."""
    db_path = tmp_path / "crossver.db"
    db.open_db(db_path)
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "跨版本索引验证句子"),
    ], summary={"title": "跨版本标题"})
    assert db.kv("fts_mode") == search_index.MODE_CONTENTLESS
    assert [x["id"] for x in db.search(q="跨版本")] == ["c1"]

    # Downgrade engine to < 3.43: drops contentless tables, rebuilds content-storing, resets backfill
    monkeypatch.setattr(search_index, "_sqlite_version_info", lambda: (3, 40, 1))
    with caplog.at_level(logging.WARNING, logger="live"):
        db.init()
    assert any("downgrade detected" in r.getMessage() for r in caplog.records)
    c = db.conn()
    ddl = c.execute("SELECT sql FROM sqlite_master WHERE name = 'sentences_fts'").fetchone()[0]
    assert "contentless_delete" not in ddl and "content=''" not in ddl
    assert db.kv("fts_mode") == search_index.MODE_CONTENT
    assert search_index.is_ready(c) is False
    # Legacy fallback serves queries cleanly before re-backfill completes
    assert [x["id"] for x in db.search(q="跨版本")] == ["c1"]
    assert search_index.backfill_all() == 1
    assert search_index.is_ready(c) is True
    assert [x["id"] for x in db.search(q="跨版本")] == ["c1"]
    assert [x["id"] for x in db.search(q="跨版本标题")] == ["c1"]

    # Reverse direction (content-storing DB opened on SQLite >= 3.43): keeps existing tables and logs info
    monkeypatch.setattr(search_index, "_sqlite_version_info", lambda: (3, 53, 1))
    caplog.clear()
    with caplog.at_level(logging.INFO, logger="live"):
        db.init()
    assert any("keeping existing tables" in r.getMessage() for r in caplog.records)
    assert db.kv("fts_mode") == search_index.MODE_CONTENT
    assert search_index.is_ready(c) is True
    assert [x["id"] for x in db.search(q="跨版本")] == ["c1"]


def test_highlight_spans_unicode_length_changes(tmp_path):
    """Characters whose .lower() or NFKC changes length (e.g. 'İ', 'ﬁ') must not shift highlight offsets."""
    db.open_db(tmp_path / "hl.db")
    c = db.conn()

    text_i = "İstanbul 声纹测试"
    for exact in (False, True):
        cq = search_index.compile_query(c, "声纹", exact=exact)
        spans = search_index.highlight_spans(text_i, cq)
        assert spans == [[9, 11]], (exact, spans)
        assert text_i[spans[0][0]:spans[0][1]] == "声纹"

    text_lig = "打开 ﬁle 声纹测试"
    cq_lig = search_index.compile_query(c, "file 声纹")
    spans_lig = search_index.highlight_spans(text_lig, cq_lig)
    assert [text_lig[a:b] for a, b in spans_lig] == ["ﬁle", "声纹"], spans_lig


def test_filtered_search_no_candidate_truncation(tmp_path):
    """3500 dense old rows must never squeeze out rare recent/who/tag filtered matches."""
    db.open_db(tmp_path / "filt.db")
    t_old = dt.datetime(2026, 9, 1, 10, 0, 0)
    t_new = dt.datetime(2026, 12, 20, 10, 0, 0)

    with db.tx() as c:
        # 70 old conversations * 50 dense sentences each = 3,500 high-BM25 old rows
        for ci in range(70):
            s0 = t_old + dt.timedelta(hours=ci)
            s1 = s0 + dt.timedelta(minutes=5)
            cid = f"c_old_{ci:03d}"
            db.insert_conversation(c, {
                "id": cid, "start": s0.isoformat(), "end": s1.isoformat(),
                "participants": ["A"], "sentences": 50, "speech_s": 120.0, "device": "mic",
            })
            db.put_summary({"conversation": cid, "status": "done", "title": f"旧记录 {ci}", "tags": ["old"]}, c)
            db.insert_sentences(c, [
                {
                    "id": f"{cid}-{j}",
                    "start": (s0 + dt.timedelta(seconds=j * 2)).isoformat(),
                    "end": (s0 + dt.timedelta(seconds=j * 2 + 1)).isoformat(),
                    "speaker": "A",
                    "text": "声纹 声纹 声纹 高密度旧句",
                    "source": "mic",
                }
                for j in range(50)
            ])
        # 10 target new conversations * 2 sparse sentences each = 20 target rows (summary does NOT contain 声纹)
        for ci in range(10):
            s0 = t_new + dt.timedelta(hours=ci)
            s1 = s0 + dt.timedelta(minutes=5)
            cid = f"c_target_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": s0.isoformat(), "end": s1.isoformat(),
                "participants": ["B", "我"], "sentences": 2, "speech_s": 120.0, "device": "mic",
            })
            db.put_summary({"conversation": cid, "status": "done", "title": f"目标会话 {ci}", "tags": ["work"]}, c)
            db.insert_sentences(c, [
                {
                    "id": f"{cid}-{j}",
                    "start": (s0 + dt.timedelta(seconds=j * 5)).isoformat(),
                    "end": (s0 + dt.timedelta(seconds=j * 5 + 1)).isoformat(),
                    "speaker": "B",
                    "text": f"这是一段普通背景说明里顺便提到声纹的第{j}句话",
                    "source": "mic",
                }
                for j in range(2)
            ])

    want_convs = {f"c_target_{ci:02d}" for ci in range(10)}
    assert len(db.search_sentences("声纹", who="B", limit=30)) == 20
    assert len(db.search_sentences("声纹", after="2026-12-19", limit=30)) == 20
    assert {x["id"] for x in db.search(q="声纹", who="B", limit=30)} == want_convs
    assert {x["id"] for x in db.search(q="声纹", tag="work", limit=30)} == want_convs
    assert {x["id"] for x in db.search(q="声纹", after="2026-12-19", limit=30)} == want_convs
    # limit <= 0 returns all 80 matching conversations without artificial cap
    assert len(db.search(q="声纹", limit=0)) == 80


def test_time_sort_long_conversation_does_not_crowd_out_older_convs(tmp_path):
    """A newest conversation with 600 matching sentences must not crowd out 40 older conversations under sort='time'."""
    db.open_db(tmp_path / "timecrowd.db")
    base = dt.datetime(2026, 12, 1, 10, 0, 0)
    with db.tx() as c:
        for ci in range(40):
            s0 = base + dt.timedelta(hours=ci)
            s1 = s0 + dt.timedelta(minutes=5)
            cid = f"c_old_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": s0.isoformat(), "end": s1.isoformat(),
                "participants": ["Alice"], "sentences": 1, "speech_s": 60.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"{cid}-0", "start": s0.isoformat(), "end": s0.isoformat(),
                "speaker": "Alice", "text": "讨论声纹算法", "source": "mic",
            }])
        # Newest conversation with 600 matching sentences
        s0 = base + dt.timedelta(hours=50)
        s1 = s0 + dt.timedelta(seconds=600)
        db.insert_conversation(c, {
            "id": "c_huge", "start": s0.isoformat(), "end": s1.isoformat(),
            "participants": ["Bob"], "sentences": 600, "speech_s": 600.0, "device": "mic",
        })
        db.insert_sentences(c, [
            {
                "id": f"huge-{j}",
                "start": (s0 + dt.timedelta(seconds=j)).isoformat(),
                "end": (s0 + dt.timedelta(seconds=j)).isoformat(),
                "speaker": "Bob",
                "text": f"第{j}句提到声纹细节",
                "source": "mic",
            }
            for j in range(600)
        ])

    p1 = db.search(q="声纹", sort="time", limit=30)
    assert len(p1) == 30
    assert p1[0]["id"] == "c_huge" and len(p1[0]["hits"]) == 2
    p2 = db.search(q="声纹", sort="time", before=p1[-1]["start"], limit=30)
    assert len(p2) == 11
    all_ids = [x["id"] for x in p1 + p2]
    assert len(set(all_ids)) == 41 and all_ids[0] == "c_huge"
    # Session filter (who='Alice') excludes c_huge BEFORE truncation -> gets all 30 on page 1 + 10 on page 2
    a1 = db.search(q="声纹", who="Alice", sort="time", limit=30)
    a2 = db.search(q="声纹", who="Alice", sort="time", before=a1[-1]["start"], limit=30)
    assert len(a1) == 30 and len(a2) == 10 and "c_huge" not in {x["id"] for x in a1 + a2}


def test_sound_search_with_q_paginates_via_searched_to(tmp_path, monkeypatch):
    """sound + q scans chronologically with X-Searched-To so matches past SCAN=50 are never silently dropped."""
    db.open_db(tmp_path / "soundq.db")
    base = dt.datetime(2026, 12, 1, 10, 0, 0)
    with db.tx() as c:
        for ci in range(60):
            s0 = base + dt.timedelta(hours=ci)
            s1 = s0 + dt.timedelta(minutes=5)
            cid = f"c_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": s0.isoformat(), "end": s1.isoformat(),
                "participants": ["我"], "sentences": 1, "speech_s": 60.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"{cid}-0", "start": s0.isoformat(), "end": s0.isoformat(),
                "speaker": "我", "text": "声纹测试录音", "source": "mic",
            }])
        # Minimal sounds row so sound_events.search sees an earliest sound timestamp
        c.execute(
            "INSERT INTO sounds VALUES ('mic', 'mn10_as@test', ?, ?, 1000, 1000, 1, ?, NULL, ?, '[]', 0, 0)",
            (db.ms(base.isoformat()), db.ms((base + dt.timedelta(hours=65)).isoformat()), b"\x00", b""),
        )

    monkeypatch.setattr(sound_events, "model", lambda: "mn10_as")
    monkeypatch.setattr(sound_events.sound, "model_id", lambda name: "mn10_as@test")
    # Only c_04 (the 56th newest conversation, beyond SCAN=50) has the 'music' sound tag
    monkeypatch.setattr(
        sound_events,
        "tags",
        lambda conv: {"covered": 5, "events": [{"event": "music", "minutes": 4, "conf": 0.9}]}
        if conv["id"] == "c_04"
        else None,
    )

    resp1 = Response()
    got1 = anyio.run(lambda: routes_api.search(resp1, q="声纹", sound="music", limit=30))
    assert got1 == []
    to1 = resp1.headers.get("X-Searched-To")
    assert to1 is not None

    resp2 = Response()
    got2 = anyio.run(lambda: routes_api.search(resp2, q="声纹", sound="music", before=to1, limit=30))
    assert [c["id"] for c in got2] == ["c_04"]
    assert "X-Searched-To" not in resp2.headers


def test_ask_and_mcp_search_time_order_and_before_pagination(tmp_path):
    """ask.t_search and mcp_server.search keep chronological newest-first order so `before` pagination never misses."""
    db.open_db(tmp_path / "askmcp.db")
    _add_conv("c_old", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "声纹 声纹 声纹 声纹 旧高密度"),
    ], summary={"title": "声纹旧讨论"})
    _add_conv("c_mid", "2026-12-02T10:00:00", "2026-12-02T10:05:00", [
        ("2026-12-02T10:01:00", "我", "声纹 声纹 中等密度"),
    ], summary={"title": "声纹中讨论"})
    _add_conv("c_new", "2026-12-03T10:00:00", "2026-12-03T10:05:00", [
        ("2026-12-03T10:01:00", "我", "今天提了一句声纹"),
    ], summary={"title": "日常记录"})

    p1 = ask.t_search(q="声纹", limit=2)
    assert [c["id"] for c in p1] == ["c_new", "c_mid"]
    p2 = ask.t_search(q="声纹", before=p1[-1]["start"], limit=2)
    assert [c["id"] for c in p2] == ["c_old"]

    md1 = mcp_server.search(q="声纹", limit=2)
    assert "c_new" in md1 and "c_mid" in md1 and "c_old" not in md1
    assert "before 设成 2026-12-02T10:00" in md1
    md2 = mcp_server.search(q="声纹", before="2026-12-02T10:00", limit=2)
    assert "c_old" in md2

    # Tool descriptions no longer claim "不分词" and explain bigram/single-char + English whole-word/prefix matching
    ask_desc = next(s["function"]["description"] for s in ask.SPECS if s["function"]["name"] == "search")
    mcp_desc = mcp_server.TOOLS["search"][1]
    for desc in (ask_desc, mcp_desc):
        assert "不分词" not in desc
        assert "二元组" in desc and "单字走原文包含" in desc
        assert "前缀" in desc and "词中间的子串" in desc


def test_backfill_concurrent_live_insert_and_replace(tmp_path):
    """Live insert_sentences and replace_sentences interleaving with resumable backfill leave zero duplicates or ghosts."""
    db_path = tmp_path / "interleave.db"
    with sqlite3.connect(db_path) as raw:
        raw.executescript(db.SCHEMA)
        raw.execute(
            "INSERT INTO conversations VALUES ('c1', '2026-12-01T10:00:00', '2026-12-01T10:20:00', '[\"我\"]', 120, 6, NULL, 'mic')"
        )
        for i in range(6):
            raw.execute(
                "INSERT INTO sentences (id, start, end, speaker, text, source) VALUES (?, ?, ?, '我', ?, 'mic')",
                (f"s{i}", f"2026-12-01T10:{i:02d}:00", f"2026-12-01T10:{i:02d}:05", f"历史旧句{i} 原始标签{i}"),
            )

    db.open_db(db_path)
    c = db.conn()
    assert search_index.is_ready(c) is False

    # Step 1: backfill first 3 rows (rowids 1..3)
    n1, done1 = search_index.backfill_step(batch_size=3)
    assert n1 == 3 and done1 is False and db.kv("fts_backfill_rowid") == 3

    # Interleaved live writes while backfill is paused midway:
    with db.tx() as t:
        # 1) Live insert of 2 brand-new sentences (rowids > cursor)
        db.insert_sentences(t, [
            {"id": "live1", "start": "2026-12-01T10:10:00", "end": "2026-12-01T10:10:05", "speaker": "我", "text": "实时写入甲", "source": "mic"},
            {"id": "live2", "start": "2026-12-01T10:11:00", "end": "2026-12-01T10:11:05", "speaker": "我", "text": "实时写入乙", "source": "mic"},
        ])
        # 2) Live replace of an ALREADY-backfilled row (s1 at 10:01)
        db.replace_sentences(
            t, "2026-12-01T10:01:00", "2026-12-01T10:01:30",
            [{"id": "s1-new", "start": "2026-12-01T10:01:00", "end": "2026-12-01T10:01:05", "speaker": "我", "text": "已回填替换句", "source": "mic"}],
            "mic",
        )
        # 3) Live replace of a NOT-YET-backfilled row (s4 at 10:04)
        db.replace_sentences(
            t, "2026-12-01T10:04:00", "2026-12-01T10:04:30",
            [{"id": "s4-new", "start": "2026-12-01T10:04:00", "end": "2026-12-01T10:04:05", "speaker": "我", "text": "未回填替换句", "source": "mic"}],
            "mic",
        )

    # Finish backfill to completion
    search_index.backfill_all(batch_size=3)
    assert search_index.is_ready(c) is True

    # Replaced old texts must be completely gone (zero ghosts); replacements, live writes & untouched rows all found once
    assert db.search_sentences("历史旧句1", fuzzy=False) == []
    assert db.search_sentences("历史旧句4", fuzzy=False) == []
    for q in ("历史旧句0", "已回填替换句", "历史旧句2", "历史旧句3", "未回填替换句", "历史旧句5", "实时写入甲", "实时写入乙"):
        hits = db.search_sentences(q, fuzzy=False)
        assert len(hits) == 1, f"expected 1 hit for {q}, got {hits}"
    live_rids = {r[0] for r in c.execute("SELECT rowid FROM sentences").fetchall()}
    assert len(live_rids) == 8
    for term in ("历史旧句1", "历史旧句4", "实时写入甲", "已回填替换句", "未回填替换句"):
        expr = search_index.compile_query(c, term).fts_strict
        rids = {r[0] for r in c.execute("SELECT rowid FROM sentences_fts WHERE sentences_fts MATCH ?", (expr,)).fetchall()}
        assert rids <= live_rids, f"ghost rowids for {term}: {rids - live_rids}"


def test_resumable_backfill_fallback_and_cli(tmp_path):
    """Pre-existing DB without FTS5 falls back to legacy instr until resumable batch backfill completes."""
    db_path = tmp_path / "legacy.db"
    # Build a pre-FTS5 database with existing rows
    with sqlite3.connect(db_path) as raw:
        raw.executescript(db.SCHEMA)
        raw.execute(
            "INSERT INTO conversations VALUES ('c1', '2026-12-01T10:00:00', '2026-12-01T10:05:00', '[\"我\"]', 60, 5, NULL, 'mic')"
        )
        raw.execute(
            "INSERT INTO summaries VALUES ('c1', 'done', 19, ?)",
            (json.dumps({"conversation": "c1", "status": "done", "title": "老数据回填验证", "summary": "测试回填"}, ensure_ascii=False),),
        )
        for i in range(5):
            raw.execute(
                "INSERT INTO sentences (id, start, end, speaker, text, source) VALUES (?, ?, ?, '我', ?, 'mic')",
                (f"s{i}", f"2026-12-01T10:0{i}:00", f"2026-12-01T10:0{i}:05", f"第{i}句 蓝牙重连测试"),
            )

    db.open_db(db_path)
    c = db.conn()
    # Pre-existing rows -> not yet ready -> legacy fallback still works!
    assert search_index.is_ready(c) is False
    legacy_got = db.search(q="蓝牙重连")
    assert [x["id"] for x in legacy_got] == ["c1"]
    assert "hits" not in legacy_got[0]

    # Resumable batch backfill (batch_size=2 -> 3 steps to finish 5 rows)
    n1, done1 = search_index.backfill_step(batch_size=2)
    assert n1 == 2 and done1 is False
    assert db.kv("fts_backfill_rowid") == 2
    assert search_index.is_ready(c) is False

    n2, done2 = search_index.backfill_step(batch_size=2)
    assert n2 == 2 and done2 is False
    assert db.kv("fts_backfill_rowid") == 4

    n3, done3 = search_index.backfill_step(batch_size=2)
    assert n3 == 1 and done3 is True
    assert search_index.is_ready(c) is True

    # Now FTS5 is active and returns hits!
    fts_got = db.search(q="蓝牙重连")
    assert [x["id"] for x in fts_got] == ["c1"]
    assert len(fts_got[0]["hits"]) == 2
    assert [x["id"] for x in db.search(q="老数据回填")] == ["c1"]

    # CLI rebuild-summaries re-syncs after a manual raw SQLite UPDATE
    c.execute(
        "UPDATE summaries SET body = ? WHERE conversation = 'c1'",
        (json.dumps({"conversation": "c1", "status": "done", "title": "手工修改后标题"}, ensure_ascii=False),),
    )
    assert db.search(q="手工修改后") == []
    assert search_index.main(["rebuild-summaries", "--db", str(db_path)]) == 0
    assert [x["id"] for x in db.search(q="手工修改后")] == ["c1"]
    assert db.search(q="老数据回填") == []

    # CLI backfill --force rebuilds cleanly
    assert search_index.main(["backfill", "--db", str(db_path), "--force", "--batch-size", "3"]) == 0
    assert search_index.is_ready(db.conn()) is True
    assert [x["id"] for x in db.search(q="蓝牙重连")] == ["c1"]


def test_relevance_rank_301_new_conv_overtakes_tied_old_convs_l2(tmp_path):
    """A new conversation tied in raw BM25 at rank #301 must rank #1 after time decay (both db.search and search_sentences)."""
    db.open_db(tmp_path / "rank301_l2.db")
    old_base = dt.datetime.now().replace(microsecond=0) - dt.timedelta(days=180)
    new_t = dt.datetime.now().replace(microsecond=0) - dt.timedelta(minutes=5)
    with db.tx() as c:
        # 1) Dense old conversation with 270 identical sentences
        db.insert_conversation(c, {
            "id": "c_dense_old", "start": old_base.isoformat(),
            "end": (old_base + dt.timedelta(seconds=300)).isoformat(),
            "participants": ["Alice"], "sentences": 270, "speech_s": 270.0, "device": "mic",
        })
        db.insert_sentences(c, [
            {
                "id": f"do-{j}", "start": (old_base + dt.timedelta(seconds=j)).isoformat(),
                "end": (old_base + dt.timedelta(seconds=j)).isoformat(),
                "speaker": "Alice", "text": "声纹测试", "source": "mic",
            }
            for j in range(270)
        ])
        # 2) 30 older distinct conversations with identical text (total 300 old matching sentences)
        for ci in range(30):
            t0 = old_base + dt.timedelta(hours=ci + 1)
            db.insert_conversation(c, {
                "id": f"c_old_{ci:02d}", "start": t0.isoformat(),
                "end": (t0 + dt.timedelta(minutes=1)).isoformat(),
                "participants": ["Alice"], "sentences": 1, "speech_s": 10.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"old-{ci}", "start": t0.isoformat(), "end": t0.isoformat(),
                "speaker": "Alice", "text": "声纹测试", "source": "mic",
            }])
        # 3) Brand-new conversation tied on raw BM25 (301st sentence in insertion order)
        db.insert_conversation(c, {
            "id": "c_new", "start": new_t.isoformat(),
            "end": (new_t + dt.timedelta(minutes=1)).isoformat(),
            "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.insert_sentences(c, [{
            "id": "new-0", "start": new_t.isoformat(), "end": new_t.isoformat(),
            "speaker": "我", "text": "声纹测试", "source": "mic",
        }])

    got = db.search(q="声纹测试", limit=30)
    assert len(got) == 30
    assert got[0]["id"] == "c_new", f"expected c_new at rank #1, got {got[0]['id']}"

    sgot = db.search_sentences(q="声纹测试", limit=30)
    assert len(sgot) == 30
    assert sgot[0]["conv_id"] == "c_new" and sgot[0]["id"] == "new-0"


def test_relevance_rank_301_new_summary_overtakes_tied_old_summaries_l1(tmp_path):
    """A new L1 summary tied in raw BM25 at rank #301 must rank #1 after time decay."""
    db.open_db(tmp_path / "rank301_l1.db")
    old_base = dt.datetime.now().replace(microsecond=0) - dt.timedelta(days=180)
    new_t = dt.datetime.now().replace(microsecond=0) - dt.timedelta(minutes=5)
    with db.tx() as c:
        for ci in range(300):
            t0 = old_base + dt.timedelta(minutes=ci * 10)
            cid = f"s_old_{ci:03d}"
            db.insert_conversation(c, {
                "id": cid, "start": t0.isoformat(), "end": (t0 + dt.timedelta(minutes=2)).isoformat(),
                "participants": ["Alice"], "sentences": 1, "speech_s": 10.0, "device": "mic",
            })
            db.put_summary({"conversation": cid, "status": "done", "title": "声纹测试", "summary": "旧摘要"}, c)
        db.insert_conversation(c, {
            "id": "snew", "start": new_t.isoformat(), "end": (new_t + dt.timedelta(minutes=2)).isoformat(),
            "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.put_summary({"conversation": "snew", "status": "done", "title": "声纹测试", "summary": "新摘要"}, c)

    got = db.search(q="声纹测试", limit=30)
    assert len(got) == 30
    assert got[0]["id"] == "snew", f"expected snew at rank #1, got {got[0]['id']}"


def test_relevance_mega_dense_conv_exceeding_cand_k_still_returns_limit(tmp_path):
    """When one newest conversation has >CANDIDATE_LIMIT hits, fallback still fills all `limit` distinct conversations."""
    db.open_db(tmp_path / "megadense.db")
    old_base = dt.datetime.now().replace(microsecond=0) - dt.timedelta(days=90)
    new_t = dt.datetime.now().replace(microsecond=0) - dt.timedelta(minutes=10)
    with db.tx() as c:
        for ci in range(35):
            t0 = old_base + dt.timedelta(hours=ci)
            cid = f"c_old_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": t0.isoformat(), "end": (t0 + dt.timedelta(minutes=2)).isoformat(),
                "participants": ["Alice"], "sentences": 1, "speech_s": 10.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"o-{ci}", "start": t0.isoformat(), "end": t0.isoformat(),
                "speaker": "Alice", "text": "声纹测试", "source": "mic",
            }])
        db.insert_conversation(c, {
            "id": "c_mega", "start": new_t.isoformat(), "end": (new_t + dt.timedelta(seconds=400)).isoformat(),
            "participants": ["我"], "sentences": 350, "speech_s": 350.0, "device": "mic",
        })
        db.insert_sentences(c, [
            {
                "id": f"m-{j}", "start": (new_t + dt.timedelta(seconds=j)).isoformat(),
                "end": (new_t + dt.timedelta(seconds=j)).isoformat(),
                "speaker": "我", "text": "声纹测试", "source": "mic",
            }
            for j in range(350)
        ])

    got = db.search(q="声纹测试", limit=30)
    assert len(got) == 30
    assert got[0]["id"] == "c_mega"
    assert len({x["id"] for x in got}) == 30


def test_mixed_single_char_cjk_l1_summary_filters_before_limit(tmp_path):
    """Mixed multi-char + single-char CJK query must push summary_contains into SQL before LIMIT."""
    db.open_db(tmp_path / "l1_mixed_cjk.db")
    base = dt.datetime(2026, 12, 1, 10, 0, 0)
    with db.tx() as c:
        # 1 older target conversation matching both "声纹" and single-char "好"
        db.insert_conversation(c, {
            "id": "c_target", "start": base.isoformat(), "end": (base + dt.timedelta(minutes=5)).isoformat(),
            "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.put_summary({"conversation": "c_target", "status": "done", "title": "声纹 好", "summary": "目标摘要"}, c)
        # 40 newer conversations matching only "声纹" (not "好")
        for ci in range(40):
            t0 = base + dt.timedelta(hours=ci + 1)
            cid = f"c_noise_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": t0.isoformat(), "end": (t0 + dt.timedelta(minutes=5)).isoformat(),
                "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": "mic",
            })
            db.put_summary({"conversation": cid, "status": "done", "title": "声纹 无关", "summary": "干扰摘要"}, c)

    got_time = db.search(q="声纹 好", sort="time", limit=30)
    assert [x["id"] for x in got_time] == ["c_target"]
    got_rel = db.search(q="声纹 好", sort="relevance", limit=30)
    assert [x["id"] for x in got_rel] == ["c_target"]


def test_drop_fts_table_unrecognized_option_fallback(tmp_path):
    """_drop_fts_table recovers cleanly via writable_schema header removal + shadow drops when DROP TABLE raises unrecognized option."""
    db.open_db(tmp_path / "drop_fallback.db")
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "声纹降级清理测试"),
    ], summary={"title": "声纹标题"})
    real_c = db.conn()

    class _LegacyDropConn:
        def __init__(self, inner):
            self._inner = inner

        @property
        def in_transaction(self):
            return self._inner.in_transaction

        def commit(self):
            return self._inner.commit()

        def execute(self, sql, params=()):
            if sql.strip() == "DROP TABLE IF EXISTS sentences_fts":
                raise sqlite3.OperationalError('unrecognized option: "contentless_delete"')
            return self._inner.execute(sql, params)

    search_index._drop_fts_table(_LegacyDropConn(real_c), "sentences_fts")
    # Virtual table and all shadow tables must be gone, with zero leaked B-tree pages
    remaining = real_c.execute(
        "SELECT name FROM sqlite_master WHERE name LIKE 'sentences_fts%' AND name != 'sentences_fts_meta'"
    ).fetchall()
    assert remaining == []
    assert [tuple(r) for r in real_c.execute("PRAGMA integrity_check").fetchall()] == [("ok",)]

    # Rebuild in content-storing mode and verify normal operation
    search_index._create_fts_tables(real_c, search_index.MODE_CONTENT)
    real_c.execute("DELETE FROM kv WHERE key IN ('fts_version', 'fts_backfill_rowid')")
    search_index.backfill_all()
    assert [x["id"] for x in db.search("声纹降级")] == ["c1"]
    assert [tuple(r) for r in real_c.execute("PRAGMA integrity_check").fetchall()] == [("ok",)]


def test_limit_non_positive_returns_all_matches_linearly(tmp_path):
    """limit <= 0 returns all matching rows/conversations for both relevance and time sorts."""
    db.open_db(tmp_path / "unlim.db")
    base = dt.datetime(2026, 12, 1, 10, 0, 0)
    with db.tx() as c:
        for ci in range(35):
            t0 = base + dt.timedelta(hours=ci)
            cid = f"c_{ci:02d}"
            db.insert_conversation(c, {
                "id": cid, "start": t0.isoformat(), "end": (t0 + dt.timedelta(minutes=5)).isoformat(),
                "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"s-{ci}", "start": t0.isoformat(), "end": t0.isoformat(),
                "speaker": "我", "text": "无限分页测试", "source": "mic",
            }])

    for lim in (0, -1):
        assert len(db.search("无限分页", limit=lim, sort="relevance")) == 35
        assert len(db.search("无限分页", limit=lim, sort="time")) == 35
        assert len(db.search_sentences("无限分页", limit=lim, sort="relevance")) == 35
        assert len(db.search_sentences("无限分页", limit=lim, sort="time")) == 35


def test_upgrade_mid_backfill_reconciles_sentences_fts_meta(tmp_path):
    """Upgrading from a pre-meta DB halfway through backfill (or with partial meta) reconciles all meta rows."""
    db_path = tmp_path / "mid_upgrade.db"
    with sqlite3.connect(db_path) as raw:
        raw.executescript(db.SCHEMA)
        raw.execute(
            "INSERT INTO conversations VALUES ('c1', '2026-12-01T10:00:00', '2026-12-01T10:20:00', '[\"我\"]', 60, 6, NULL, 'mic')"
        )
        for i in range(6):
            raw.execute(
                "INSERT INTO sentences (id, start, end, speaker, text, source) VALUES (?, ?, ?, '我', ?, 'mic')",
                (f"s{i}", f"2026-12-01T10:{i:02d}:00", f"2026-12-01T10:{i:02d}:05", f"第{i}句 声纹测试"),
            )
        # Simulate pre-meta 89601fd state: FTS5 tables exist without sentences_fts_meta, backfilled 3 of 6 rows
        raw.execute("CREATE VIRTUAL TABLE sentences_fts USING fts5(tok, tokenize='unicode61 remove_diacritics 2')")
        raw.execute(
            "CREATE VIRTUAL TABLE summaries_fts USING fts5("
            "title, summary, tags, topics, todos, decisions, tokenize='unicode61 remove_diacritics 2')"
        )
        for rid in (1, 2, 3):
            tok = search_index.tokenize(f"第{rid - 1}句 声纹测试")
            raw.execute("INSERT INTO sentences_fts(rowid, tok) VALUES (?, ?)", (rid, tok))
        raw.execute("INSERT OR REPLACE INTO kv VALUES ('fts_mode', ?)", (json.dumps(search_index.MODE_CONTENT),))
        raw.execute("INSERT OR REPLACE INTO kv VALUES ('fts_backfill_rowid', '3')")
        raw.commit()

    db.open_db(db_path)
    c = db.conn()
    # ensure_schema reconciled meta rows even though backfill is not ready yet
    assert search_index.is_ready(c) is False
    meta_rids = {r[0] for r in c.execute("SELECT rowid FROM sentences_fts_meta").fetchall()}
    assert {1, 2, 3} <= meta_rids

    # Finish backfill -> ALL 6 sentences must be searchable in relevance mode (not just 3..5)
    search_index.backfill_all(batch_size=3)
    assert search_index.is_ready(c) is True
    assert len(db.search_sentences("声纹测试", limit=10, sort="relevance")) == 6
    for i in range(6):
        assert [r["id"] for r in db.search(f"第{i}句", sort="relevance")] == ["c1"]

    # Also test partial meta state (some rows present, old rows missing, fts_meta_version unset)
    c.execute("DELETE FROM sentences_fts_meta WHERE rowid IN (1, 2)")
    c.execute("DELETE FROM kv WHERE key = 'fts_meta_version'")
    search_index.ensure_schema(c)
    assert len(db.search_sentences("声纹测试", limit=10, sort="relevance")) == 6
    assert [r["id"] for r in db.search("第0句", sort="relevance")] == ["c1"]


def test_overlapping_convs_ownership_matches_sql_with_filters_and_dense_time(tmp_path):
    """Sentence ownership always resolves against ALL conversations (latest start wins), never filtered subsets or interval duplicates."""
    db.open_db(tmp_path / "overlap.db")
    with db.tx() as c:
        # 1) Same-device overlap: A (Alice, 10:00-10:10) and B (Bob, 10:05-10:15); sentence at 10:06 belongs to B
        db.insert_conversation(c, {
            "id": "A", "start": "2026-12-01T10:00:00", "end": "2026-12-01T10:10:00",
            "participants": ["Alice"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.insert_conversation(c, {
            "id": "B", "start": "2026-12-01T10:05:00", "end": "2026-12-01T10:15:00",
            "participants": ["Bob"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.insert_sentences(c, [{
            "id": "s_ab", "start": "2026-12-01T10:06:00", "end": "2026-12-01T10:06:05",
            "speaker": "Bob", "text": "重叠归属甲", "source": "mic",
        }])
        # 2) Legacy device IS NULL overlap: C (mic, 11:00-11:10, Alice) vs D (NULL, 11:05-11:15, Bob); sentence at 11:06 belongs to D
        db.insert_conversation(c, {
            "id": "C", "start": "2026-12-01T11:00:00", "end": "2026-12-01T11:10:00",
            "participants": ["Alice"], "sentences": 1, "speech_s": 10.0, "device": "mic",
        })
        db.insert_conversation(c, {
            "id": "D", "start": "2026-12-01T11:05:00", "end": "2026-12-01T11:15:00",
            "participants": ["Bob"], "sentences": 1, "speech_s": 10.0, "device": None,
        })
        db.insert_sentences(c, [{
            "id": "s_cd", "start": "2026-12-01T11:06:00", "end": "2026-12-01T11:06:05",
            "speaker": "Bob", "text": "重叠归属乙", "source": "mic",
        }])

    assert [r["id"] for r in db.search("重叠归属甲", sort="relevance")] == ["B"]
    assert [r["id"] for r in db.search("重叠归属甲", sort="time")] == ["B"]
    assert db.search("重叠归属甲", who="Alice", sort="relevance") == []
    assert db.search("重叠归属甲", who="Alice", sort="time") == []
    assert db.search("重叠归属甲", who="Alice", exact=True) == []

    assert [r["id"] for r in db.search("重叠归属乙", sort="relevance")] == ["D"]
    assert db.search("重叠归属乙", who="Alice", sort="relevance") == []
    assert db.search("重叠归属乙", who="Alice", sort="time") == []

    # 3) Dense sort="time" (>2000 matching rids): E starts 1s before F; 2005 sentences at base belong strictly to F
    base = dt.datetime(2026, 12, 2, 10, 0, 0)
    with db.tx() as c:
        db.insert_conversation(c, {
            "id": "E", "start": (base - dt.timedelta(seconds=1)).isoformat(),
            "end": (base + dt.timedelta(seconds=10)).isoformat(),
            "participants": ["Alice"], "sentences": 0, "speech_s": 10.0, "device": "mic",
        })
        db.insert_conversation(c, {
            "id": "F", "start": base.isoformat(),
            "end": (base + dt.timedelta(seconds=10)).isoformat(),
            "participants": ["Bob"], "sentences": 2005, "speech_s": 10.0, "device": "mic",
        })
        db.insert_sentences(c, [
            {
                "id": f"df-{j}", "start": base.isoformat(), "end": base.isoformat(),
                "speaker": "Bob", "text": f"稠密重叠词 第{j}句", "source": "mic",
            }
            for j in range(2005)
        ])

    assert [r["id"] for r in db.search("稠密重叠词", sort="time", limit=30)] == ["F"]
    assert [r["id"] for r in db.search("稠密重叠词", sort="time", limit=0)] == ["F"]
    assert [r["id"] for r in db.search("稠密重叠词", sort="relevance", limit=30)] == ["F"]
    assert db.search("稠密重叠词", who="Alice", sort="time", limit=30) == []


def test_drop_fts_table_crash_orphan_shadows_recovery_and_tx_guard(tmp_path):
    """Startup recovers cleanly from orphan FTS5 shadow tables left by an interrupted drop, and refuses to commit an open tx."""
    db_path = tmp_path / "orphan_crash.db"
    db.open_db(db_path)
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "崩溃恢复验证"),
    ], summary={"title": "恢复标题"})
    c = db.conn()

    # 1) Calling _drop_fts_table fallback inside an open transaction must raise RuntimeError (never silently commit outer tx)
    class _FailDropInTx:
        def __init__(self, inner):
            self._inner = inner

        @property
        def in_transaction(self):
            return self._inner.in_transaction

        def execute(self, sql, params=()):
            if sql.strip() == "DROP TABLE IF EXISTS sentences_fts":
                raise sqlite3.OperationalError('unrecognized option: "contentless_delete"')
            return self._inner.execute(sql, params)

    class _AbortTx(Exception):
        pass

    with pytest.raises(_AbortTx):
        with db.tx() as t:
            t.execute("INSERT OR REPLACE INTO kv VALUES ('outer_tx_marker', '\"pending\"')")
            with pytest.raises(RuntimeError, match="open transaction"):
                search_index._drop_fts_table(_FailDropInTx(t), "sentences_fts")
            assert t.in_transaction is True
            raise _AbortTx()
    # Rollback must have worked (outer tx was NOT committed by _drop_fts_table)
    assert c.execute("SELECT value FROM kv WHERE key = 'outer_tx_marker'").fetchone() is None

    # 2) Simulate crash right after removing virtual table header from sqlite_master while shadow tables remain
    c.execute("PRAGMA writable_schema = ON")
    try:
        c.execute("DELETE FROM sqlite_master WHERE type = 'table' AND name = 'sentences_fts'")
    finally:
        c.execute("PRAGMA writable_schema = RESET")
    # Confirm virtual table is gone but shadow tables remain as orphans
    assert c.execute("SELECT 1 FROM sqlite_master WHERE name = 'sentences_fts'").fetchone() is None
    assert c.execute("SELECT 1 FROM sqlite_master WHERE name = 'sentences_fts_data'").fetchone() is not None

    # Next startup via ensure_schema must clean orphan shadows, recreate FTS5, reset readiness, and recover cleanly
    search_index.ensure_schema(c)
    assert search_index.is_ready(c) is False
    assert [tuple(r) for r in c.execute("PRAGMA integrity_check").fetchall()] == [("ok",)]
    assert [r["id"] for r in db.search("崩溃恢复")] == ["c1"]  # legacy fallback works immediately
    search_index.backfill_all()
    assert search_index.is_ready(c) is True
    assert [r["id"] for r in db.search("崩溃恢复")] == ["c1"]
    assert [tuple(r) for r in c.execute("PRAGMA integrity_check").fetchall()] == [("ok",)]


def test_top2_hits_complete_when_second_hit_falls_outside_cand_k(tmp_path):
    """A winning conversation whose 2nd matching sentence ranks beyond cand_k still returns both Top-2 hits."""
    db.open_db(tmp_path / "top2_complete.db")
    t_now = dt.datetime.now().replace(microsecond=0) - dt.timedelta(minutes=5)
    t_old = t_now - dt.timedelta(days=120)
    with db.tx() as c:
        # Target conv A: 1 very strong short hit + 1 very weak long hit (ranks beyond cand_k=300)
        db.insert_conversation(c, {
            "id": "A", "start": t_now.isoformat(), "end": (t_now + dt.timedelta(minutes=5)).isoformat(),
            "participants": ["我"], "sentences": 2, "speech_s": 10.0, "device": "mic",
        })
        filler = " ".join(f"无关背景填充词{k}" for k in range(30))
        db.insert_sentences(c, [
            {
                "id": "A-strong", "start": t_now.isoformat(), "end": t_now.isoformat(),
                "speaker": "我", "text": "声纹 声纹 声纹", "source": "mic",
            },
            {
                "id": "A-weak", "start": (t_now + dt.timedelta(seconds=30)).isoformat(),
                "end": (t_now + dt.timedelta(seconds=30)).isoformat(),
                "speaker": "我", "text": f"{filler} 声纹 {filler}", "source": "mic",
            },
        ])
        # 305 other conversations with medium-strength single hits that crowd A-weak past cand_k=300
        for ci in range(305):
            ts = t_old + dt.timedelta(minutes=ci)
            cid = f"m_{ci:03d}"
            db.insert_conversation(c, {
                "id": cid, "start": ts.isoformat(), "end": (ts + dt.timedelta(seconds=30)).isoformat(),
                "participants": ["Alice"], "sentences": 1, "speech_s": 5.0, "device": "mic",
            })
            db.insert_sentences(c, [{
                "id": f"ms-{ci}", "start": ts.isoformat(), "end": ts.isoformat(),
                "speaker": "Alice", "text": "声纹 测试", "source": "mic",
            }])

    got = db.search("声纹", limit=30, sort="relevance")
    assert len(got) == 30 and got[0]["id"] == "A"
    assert [h["id"] for h in got[0]["hits"]] == ["A-strong", "A-weak"]


def test_conv_cache_safe_across_closed_reopened_connections(tmp_path):
    """_all_convs_cached validates connection identity (`entry[0] is c`), preventing stale reads if id(conn) is reused."""
    p1 = tmp_path / "db1.db"
    p2 = tmp_path / "db2.db"
    db.open_db(p1)
    _add_conv("c_db1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "缓存隔离测试"),
    ])
    assert [r["id"] for r in db.search("缓存隔离")] == ["c_db1"]
    old_c = db._local.c.pop(p1)
    old_c.close()

    db.open_db(p2)
    _add_conv("c_db2", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "缓存隔离测试"),
    ])
    assert [r["id"] for r in db.search("缓存隔离")] == ["c_db2"]


def test_l1_certification_exact_cutoff_equality(tmp_path, monkeypatch):
    """PR #517 boundary: an L1-only conv whose `_combine(last_score, l1_sc) == cutoff` (exact equality)
    must be resolved via `<= cutoff`, not skipped by `< cutoff`."""
    fixed_now_jd = 2461032.5  # 2026-12-22T00:00:00 UTC
    monkeypatch.setattr(db, "_now_jd", lambda: fixed_now_jd)
    monkeypatch.setattr(search_index, "CANDIDATE_LIMIT", 10)
    db.open_db(tmp_path / "cutoff_eq.db")

    t_conv = "2026-12-10T10:00:00"
    t_end = "2026-12-10T10:20:00"
    t_sent = "2026-12-10T10:05:00"

    with db.tx() as c:
        # Two conversations with IDENTICAL start time and IDENTICAL L1 summaries (bit-for-bit equal l1_sc).
        # `a_tie` < `b_top` lexicographically, so on equal final combined score `a_tie` MUST win rank #1.
        for cid, dev in (("a_tie", "dev_a"), ("b_top", "dev_b")):
            db.insert_conversation(c, {
                "id": cid, "start": t_conv, "end": t_end,
                "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": dev,
            })
            db.put_summary({
                "conversation": cid, "status": "done",
                "title": "声纹", "summary": "讨论声纹", "tags": ["声纹"],
            }, c)
        # Insert `a_tie`'s sentence FIRST (lowest rowid -> falls outside cand_k=10 on tiebreak `rowid DESC`),
        # then 9 identical filler sentences on unrelated conversations (no L1), then `b_top`'s sentence LAST
        # (highest rowid -> lands inside cand_k=10). All 11 sentences share identical text & start -> identical
        # L2 score == last_score, so `_combine(last_score, l1_sc(a_tie)) == cutoff` bit-for-bit!
        db.insert_sentences(c, [{
            "id": "s_a_tie", "start": t_sent, "end": t_sent,
            "speaker": "我", "text": "声纹 填充词甲 填充词乙", "source": "dev_a",
        }])
        for i in range(9):
            fcid = f"z_fill_{i:02d}"
            fdev = f"dev_f_{i:02d}"
            db.insert_conversation(c, {
                "id": fcid, "start": t_conv, "end": t_end,
                "participants": ["我"], "sentences": 1, "speech_s": 10.0, "device": fdev,
            })
            db.insert_sentences(c, [{
                "id": f"s_fill_{i}", "start": t_sent, "end": t_sent,
                "speaker": "我", "text": "声纹 填充词甲 填充词乙", "source": fdev,
            }])
        db.insert_sentences(c, [{
            "id": "s_b_top", "start": t_sent, "end": t_sent,
            "speaker": "我", "text": "声纹 填充词甲 填充词乙", "source": "dev_b",
        }])

    got = db.search("声纹", limit=1, sort="relevance")
    assert [r["id"] for r in got] == ["a_tie"], f"expected a_tie via <= cutoff tie-break, got {[r['id'] for r in got]}"
    assert [h["id"] for h in got[0]["hits"]] == ["s_a_tie"]


def _oracle_text_ok(text: str | None, needles: list[str]) -> bool:
    if not needles:
        return True
    if not isinstance(text, str):
        return False
    tl = text.lower()
    return all(n.lower() in tl for n in needles)


def _oracle_search_sentences(c: sqlite3.Connection, fixed_now_jd: float, q: str, **kw) -> list[tuple[int, str, str | None]]:
    after, before, source, who = kw.get("after", ""), kw.get("before", ""), kw.get("source", ""), kw.get("who", "")
    limit, sort = kw.get("limit", 30), kw.get("sort", "relevance") or "relevance"
    exact, local, fuzzy = kw.get("exact", False), kw.get("local", True), kw.get("fuzzy", True)
    cq = search_index.compile_query(c, q, local=local, exact=exact)
    if cq.mode == "empty":
        return []
    if cq.mode == "instr":
        needles = [cq.exact_literal] if cq.exact_literal else list(cq.instr_terms)
        rows = c.execute(
            """SELECT s.rowid, s.id, s.start, s.speaker, s.text, s.source,
                      (SELECT k.id FROM conversations k
                       WHERE k.start <= s.start AND k.end >= s.start
                         AND (k.device IS NULL OR k.device = s.source)
                       ORDER BY k.start DESC, k.rowid DESC LIMIT 1) AS conv_id
               FROM sentences s ORDER BY s.start DESC, s.rowid DESC"""
        ).fetchall()
        out = [
            (r["rowid"], r["id"], r["conv_id"])
            for r in rows
            if _oracle_text_ok(r["text"], needles)
            and (not after or r["start"] >= after)
            and (not before or r["start"] < before)
            and (not source or r["source"] == source)
            and (not who or r["speaker"] == who)
        ]
        return out[:limit] if limit > 0 else out

    def _run(expr: str):
        rows = c.execute(
            f"""SELECT s.rowid, s.id, s.start, s.speaker, s.text, s.source,
                       bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                           1.0 + coalesce(max(0.0, (? - julianday(s.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                       )) AS score,
                       (SELECT k.id FROM conversations k
                        WHERE k.start <= s.start AND k.end >= s.start
                          AND (k.device IS NULL OR k.device = s.source)
                        ORDER BY k.start DESC, k.rowid DESC LIMIT 1) AS conv_id
                FROM sentences_fts JOIN sentences s ON s.rowid = sentences_fts.rowid
                WHERE sentences_fts MATCH ?""",
            (fixed_now_jd, expr),
        ).fetchall()
        flt = [
            r for r in rows
            if _oracle_text_ok(r["text"], cq.instr_terms)
            and (not after or r["start"] >= after)
            and (not before or r["start"] < before)
            and (not source or r["source"] == source)
            and (not who or r["speaker"] == who)
        ]
        flt.sort(key=lambda r: (r["start"], r["rowid"]), reverse=True)
        if sort != "time":
            flt.sort(key=lambda r: r["score"])
        if limit > 0:
            flt = flt[:limit]
        return [(r["rowid"], r["id"], r["conv_id"]) for r in flt]

    res = _run(cq.fts_strict)
    if not res and fuzzy and cq.fts_relaxed:
        res = _run(cq.fts_relaxed)
    return res


def _oracle_search(c: sqlite3.Connection, fixed_now_jd: float, q: str, **kw) -> list[tuple[str, list[str]]]:
    tag, who, after, before = kw.get("tag", ""), kw.get("who", ""), kw.get("after", ""), kw.get("before", "")
    limit, sort_mode, device = kw.get("limit", 30), kw.get("sort", "") or "relevance", kw.get("device", "")
    exact, local, fuzzy = kw.get("exact", False), kw.get("local", False), kw.get("fuzzy", True)
    cq = search_index.compile_query(c, q, local=local, exact=exact)
    if cq.mode == "empty":
        return []
    all_convs = c.execute(
        "SELECT c.id, c.start, c.end, c.participants, c.device, c.rowid, s.body"
        " FROM conversations c LEFT JOIN summaries s ON s.conversation = c.id"
        " ORDER BY c.start DESC, c.rowid DESC"
    ).fetchall()
    valid, conv_order = {}, {}
    for r in all_convs:
        if (after and r["start"] < after) or (before and r["start"] >= before) or (device and r["device"] != device):
            continue
        if who and who not in (json.loads(r["participants"]) if r["participants"] else []):
            continue
        summ = json.loads(r["body"]) if r["body"] else None
        if tag and (not summ or tag not in (summ.get("tags") or [])):
            continue
        valid[r["id"]] = (r, summ)
        conv_order[r["id"]] = (r["start"], r["rowid"])

    if cq.mode == "instr":
        needles = [cq.exact_literal] if cq.exact_literal else list(cq.instr_terms)
        rows = c.execute(
            """SELECT s.rowid, s.id, s.start, s.text,
                      (SELECT k.id FROM conversations k
                       WHERE k.start <= s.start AND k.end >= s.start
                         AND (k.device IS NULL OR k.device = s.source)
                       ORDER BY k.start DESC, k.rowid DESC LIMIT 1) AS conv_id
               FROM sentences s ORDER BY s.start ASC, s.rowid ASC"""
        ).fetchall()
        hits_by_conv: dict[str, list[str]] = {}
        for r in rows:
            if r["conv_id"] in valid and _oracle_text_ok(r["text"], needles):
                hits_by_conv.setdefault(r["conv_id"], []).append(r["id"])
        out = []
        for cid in sorted(valid, key=lambda x: conv_order[x], reverse=True):
            _, summ = valid[cid]
            meta_hit = bool(summ and _oracle_text_ok(" ".join(search_index.summary_plain_parts(summ)), needles))
            hs = hits_by_conv.get(cid, [])[:2]
            if meta_hit or hs:
                out.append((cid, hs))
                if limit > 0 and len(out) >= limit:
                    break
        return out

    def _run(expr: str):
        s_rows = c.execute(
            f"""SELECT s.rowid, s.id, s.start, s.text,
                       bm25(sentences_fts) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                           1.0 + coalesce(max(0.0, (? - julianday(s.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                       )) AS score,
                       (SELECT k.id FROM conversations k
                        WHERE k.start <= s.start AND k.end >= s.start
                          AND (k.device IS NULL OR k.device = s.source)
                        ORDER BY k.start DESC, k.rowid DESC LIMIT 1) AS conv_id
                FROM sentences_fts JOIN sentences s ON s.rowid = sentences_fts.rowid
                WHERE sentences_fts MATCH ?""",
            (fixed_now_jd, expr),
        ).fetchall()
        l2_by_conv: dict[str, list[tuple[float, str, int, str]]] = {}
        for r in s_rows:
            if r["conv_id"] in valid and _oracle_text_ok(r["text"], cq.instr_terms):
                l2_by_conv.setdefault(r["conv_id"], []).append((float(r["score"]), r["start"], r["rowid"], r["id"]))
        l1_rows = c.execute(
            f"""SELECT c.id,
                       bm25(summaries_fts, ?, ?, ?, ?, ?, ?) * (1.0 + {search_index.TIME_DECAY_BOOST} / (
                           1.0 + coalesce(max(0.0, (? - julianday(c.start)) / {search_index.TIME_DECAY_HALF_DAYS}), 0.0)
                       )) AS score
                FROM summaries_fts JOIN summaries sm ON sm.rowid = summaries_fts.rowid
                JOIN conversations c ON c.id = sm.conversation
                WHERE summaries_fts MATCH ?""",
            (*search_index.SUMMARY_WEIGHTS, fixed_now_jd, expr),
        ).fetchall()
        l1_by_conv = {}
        for r in l1_rows:
            cid = r["id"]
            if cid not in valid:
                continue
            _, summ = valid[cid]
            if cq.instr_terms and (not summ or not _oracle_text_ok(" ".join(search_index.summary_plain_parts(summ)), cq.instr_terms)):
                continue
            l1_by_conv[cid] = float(r["score"])

        all_cids = set(l2_by_conv) | set(l1_by_conv)
        if not all_cids:
            return []
        if sort_mode == "time":
            ordered = sorted(all_cids, key=lambda cid: conv_order[cid], reverse=True)
            if limit > 0:
                ordered = ordered[:limit]
            return [(cid, [x[3] for x in sorted(l2_by_conv.get(cid, []), key=lambda x: (x[1], x[2]))[:2]]) for cid in ordered]
        scored = []
        for cid in all_cids:
            hs = sorted(l2_by_conv.get(cid, []), key=lambda x: (x[0], x[1], x[2]))
            s_sc = hs[0][0] if hs else None
            l1_sc = l1_by_conv.get(cid)
            sc = (min(s_sc, l1_sc) + 0.15 * max(s_sc, l1_sc)) if (s_sc is not None and l1_sc is not None) else (s_sc if s_sc is not None else l1_sc)
            scored.append((sc, conv_order[cid][0], cid, [x[3] for x in hs[:2]]))
        scored.sort(key=lambda x: x[2])
        scored.sort(key=lambda x: x[1], reverse=True)
        scored.sort(key=lambda x: x[0])
        if limit > 0:
            scored = scored[:limit]
        return [(x[2], x[3]) for x in scored]

    res = _run(cq.fts_strict)
    if not res and fuzzy and cq.fts_relaxed:
        res = _run(cq.fts_relaxed)
    return res


def test_randomized_property_oracle_20_seeds(tmp_path, monkeypatch):
    """Property-based differential test (20 fixed seeds) comparing db.search & db.search_sentences to pure SQL oracle."""
    import random

    fixed_now_jd = 2461031.5  # 2026-12-22T00:00:00 UTC
    monkeypatch.setattr(db, "_now_jd", lambda: fixed_now_jd)
    base = dt.datetime(2026, 7, 1, 8, 0, 0)
    devices = ["mic1", "mic2", None]
    speakers = ["我", "Alice", "Bob", "Carol"]
    tags_pool = ["work", "life", "dev"]
    words_pool = ["声纹", "蓝牙", "这个", "测试", "docker", "好", "快", "日志", "方案"]

    for seed in range(20):
        rng = random.Random(seed)
        db_path = tmp_path / f"prop_{seed}.db"
        db.open_db(db_path)
        force_dense = seed in (0, 10)
        n_convs = rng.randint(12, 35)
        convs_meta = []
        with db.tx() as c:
            for ci in range(n_convs):
                if ci > 0 and rng.random() < 0.35:
                    prev_s = convs_meta[rng.randrange(len(convs_meta))][1]
                    c_start = prev_s + dt.timedelta(seconds=rng.choice([0, 30, 60, -30]))
                else:
                    c_start = base + dt.timedelta(days=rng.randint(0, 170), minutes=rng.randint(0, 1400))
                c_end = c_start + dt.timedelta(seconds=rng.randint(120, 900))
                dev = rng.choice(devices)
                parts = rng.sample(speakers, k=rng.randint(1, 3))
                cid = f"c{ci:03d}"
                convs_meta.append((cid, c_start, c_end, dev, parts))
                db.insert_conversation(c, {
                    "id": cid, "start": c_start.isoformat(), "end": c_end.isoformat(),
                    "participants": parts, "sentences": 1, "speech_s": 10.0, "device": dev,
                })
                if rng.random() < 0.85:
                    db.put_summary({
                        "conversation": cid, "status": "done",
                        "title": " ".join(rng.choices(words_pool, k=rng.randint(1, 3))),
                        "summary": " ".join(rng.choices(words_pool, k=rng.randint(1, 4))),
                        "tags": rng.sample(tags_pool, k=rng.randint(1, 2)),
                    }, c)
            sent_rows = []
            sid = 0
            dense_idx = rng.randrange(n_convs)
            for ci, (cid, c_start, c_end, dev, parts) in enumerate(convs_meta):
                n_s = 2050 if (force_dense and ci == dense_idx) else (rng.randint(50, 90) if ci == dense_idx else rng.randint(1, 8))
                dur = max(1, int((c_end - c_start).total_seconds()))
                for j in range(n_s):
                    st = c_start + dt.timedelta(seconds=rng.randint(0, dur))
                    src = dev if dev is not None else rng.choice(["mic1", "mic2"])
                    txt = f"这个 声纹 第{j}句" if (force_dense and ci == dense_idx) else " ".join(rng.choices(words_pool, k=rng.randint(1, 5)))
                    sent_rows.append({
                        "id": f"s{sid}", "start": st.isoformat(), "end": st.isoformat(),
                        "speaker": rng.choice(parts), "text": txt, "source": src,
                    })
                    sid += 1
            sent_rows.append({"id": "orph0", "start": (base - dt.timedelta(days=5)).isoformat(), "end": (base - dt.timedelta(days=5)).isoformat(), "speaker": "我", "text": "声纹 这个 孤儿句", "source": "mic1"})
            db.insert_sentences(c, sent_rows)

        c = db.conn()
        orig_cand = search_index.CANDIDATE_LIMIT
        if not force_dense and seed % 2 == 0:
            monkeypatch.setattr(search_index, "CANDIDATE_LIMIT", rng.choice([5, 10, 20]))
        try:
            mid_t = (base + dt.timedelta(days=rng.randint(20, 150))).isoformat()
            for q in (rng.choice(["声纹", "蓝牙 方案", "docker", "好", "声纹 测试"]), "这个", "声纹 好"):
                for sort_mode in ("relevance", "time"):
                    for lim in (1, 30, 0):
                        kw = dict(
                            q=q,
                            who=rng.choice(["", "", "Alice", "Bob"]),
                            tag=rng.choice(["", "", "work", "life"]),
                            after=mid_t if rng.random() < 0.25 else "",
                            before=mid_t if rng.random() < 0.25 else "",
                            device=rng.choice(["", "", "mic1"]),
                            limit=lim,
                            sort=sort_mode,
                            exact=(q == "声纹" and rng.random() < 0.15),
                        )
                        if kw["after"] and kw["before"] and kw["after"] >= kw["before"]:
                            kw["before"] = ""
                        got = [(r["id"], [h["id"] for h in r["hits"]]) for r in db.search(**kw)]
                        exp = _oracle_search(c, fixed_now_jd, **kw)
                        assert got == exp, f"seed={seed} db.search mismatch kw={kw}\ngot={got}\nexp={exp}"
                for sort_mode in ("relevance", "time"):
                    for lim in (1, 10, 0):
                        skw = dict(
                            q=q,
                            who=rng.choice(["", "Alice"]),
                            source=rng.choice(["", "mic1"]),
                            after=mid_t if rng.random() < 0.25 else "",
                            limit=lim,
                            sort=sort_mode,
                        )
                        sgot = [(r["rowid"], r["id"], r["conv_id"]) for r in db.search_sentences(**skw)]
                        sexp = _oracle_search_sentences(c, fixed_now_jd, **skw)
                        assert sgot == sexp, f"seed={seed} db.search_sentences mismatch skw={skw}\ngot={sgot}\nexp={sexp}"
        finally:
            monkeypatch.setattr(search_index, "CANDIDATE_LIMIT", orig_cand)
            old_c = db._local.c.pop(db_path, None)
            if old_c is not None:
                old_c.close()
