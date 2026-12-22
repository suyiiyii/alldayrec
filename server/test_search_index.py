"""FTS5 bigram index, shared search APIs, resumable backfill, ghost-row prevention, and SQLite <3.43 fallback."""
import datetime as dt
import json
import sqlite3

import anyio
import pytest
from fastapi import HTTPException, Response

from alldayrec import db, late_merge, routes_api, search_index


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

    # 1) replace_sentences removes old FTS rows and indexes new ones
    _add_conv("c1", "2026-12-01T10:00:00", "2026-12-01T10:05:00", [
        ("2026-12-01T10:01:00", "我", "这是一条原始报文内容"),
    ], summary={"title": "旧版标题记录"})
    assert [x["id"] for x in db.search(q="原始报文")] == ["c1"]
    with db.tx() as t:
        db.replace_sentences(
            t,
            "2026-12-01T10:00:00",
            "2026-12-01T10:05:00",
            [{"id": "c1-new", "start": "2026-12-01T10:01:00", "end": "2026-12-01T10:01:05", "speaker": "我", "text": "这是一条替换内容记录", "source": "mic"}],
            "mic",
        )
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


def test_zero_ghost_rows_contentless(tmp_path):
    assert search_index.supports_contentless_delete() is True
    _exercise_lifecycle_zero_ghosts(tmp_path)
    ddl = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'sentences_fts'").fetchone()[0]
    assert "contentless_delete=1" in ddl


def test_sqlite_under_343_degradation_path(tmp_path, monkeypatch):
    """Simulate SQLite < 3.43: automatically falls back to standard content-storing FTS5 tables."""
    monkeypatch.setattr(search_index, "_sqlite_version_info", lambda: (3, 40, 1))
    assert search_index.supports_contentless_delete() is False
    _exercise_lifecycle_zero_ghosts(tmp_path)
    ddl_s = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'sentences_fts'").fetchone()[0]
    ddl_m = db.conn().execute("SELECT sql FROM sqlite_master WHERE name = 'summaries_fts'").fetchone()[0]
    assert "contentless_delete" not in ddl_s and "content=''" not in ddl_s
    assert "contentless_delete" not in ddl_m and "content=''" not in ddl_m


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
