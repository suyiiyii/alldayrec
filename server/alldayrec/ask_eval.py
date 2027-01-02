"""Fixed questions to ask.py against a live.db opened read only, the right conversations for each found from the
data itself (the people, days and tags in the questions are picked by query, so it runs on any instance). One JSON
line per question, then the totals (including prompt / completion / cached prompt tokens and tool_chars).
Acceptance: Q1-Q10 cites right >= 8/10, Q11 passes, no made-up citation, median < 20 s; Q12-Q15 >= 75%;
mean tool_chars drops >= 40% vs baseline.
The lines carry the question and the answer: keep them local, report only the numbers.

    uv run python -m alldayrec.ask_eval <live.db> [Q1 Q3 ...] [--first N] [--tenant <id>] [--media-view]

On the server host against an instance, read only, nothing left there (the modules go to a temp dir,
ASK_LLM_* / LLM_* / LOCAL_TERMS_* come from its .env):
    cd server; { echo 'set -e; d=$(mktemp -d); trap "rm -rf $d" EXIT; base64 -d <<"X" | tar -xzC $d'
      tar -cz alldayrec/{__init__,account_time,ask,ask_eval,conversations,core,db,db_connection,db_schema,device_registry,infer,local_asr,local_terms,memory,memory_writes,model_client,net,search_index,simultaneous,speakers,summary,tenant,threads,time_protocol,todo_extraction,todo_store,vad_postprocessor,ws}.py | base64; echo X
      echo 'eval "$(grep -E "^((ASK_)?LLM_(BASE_URL|API_KEY|MODEL|EXTRA)|LLM_FALLBACK_(BASE_URL|API_KEY|MODEL)|LOCAL_TERMS_(TENANTS|SEEDS))=" <install dir>/.env | sed "s/^/export /")"'
      echo 'cd $d && <install dir>/server/.venv/bin/python -m alldayrec.ask_eval <install dir>/data/live.db "$@"'; } > eval.sh
    ssh <user>@<host> 'bash -s -- --first 3' < eval.sh > sample.jsonl
    ssh <user>@<host> 'bash -s' < eval.sh > answers.jsonl
"""
import argparse
import collections
import datetime as dt
import json
from pathlib import Path
import re
import statistics
import time

import anyio

from alldayrec import ask
from alldayrec import db
from alldayrec import tenant
from alldayrec.speakers import ANON

NEVER = ("南极科考", "考潜水证", "买游艇", "火星移民", "冰岛看极光")  # Q7 asks about the first one no sentence or summary has
ALL_QIDS = tuple(f"Q{i}" for i in range(1, 16))
Q12_Q15 = ("Q12", "Q13", "Q14", "Q15")
Q16_Q20 = ("Q16", "Q17", "Q18", "Q19", "Q20")

_STOPWORDS = frozenset({
    "然后", "就是", "那个", "这个", "什么", "没有", "可以", "不是", "我们", "你们", "他们", "她们", "觉得",
    "应该", "时候", "一下", "知道", "因为", "所以", "如果", "但是", "比较", "可能", "已经", "还是", "或者",
    "这样", "那样", "怎么", "为什么", "今天", "明天", "昨天", "东西", "问题", "地方", "情况", "感觉", "其实",
    "确实", "大概", "基本", "需要", "开始", "结束", "直接", "特别", "非常", "一直", "完全", "一般", "好像",
    "肯定", "当然", "反正", "不过", "而且", "虽然", "另外", "包括", "主要", "具体", "相关", "左右", "前后",
    "里面", "外面", "上面", "下面", "现在", "以前", "以后", "一点", "一些", "一个", "这种", "那种", "自己",
    "大家", "的话", "不行", "好的", "行吧", "对吧", "对啊", "是的", "嗯嗯", "哈哈", "看看", "试试", "那边",
    "这边", "那里", "这里", "出来", "进去", "过来", "过去", "起来", "下去", "回来", "回去", "一下", "一点",
    "的话", "意思", "时间", "事情", "工作", "生活", "手机", "电脑", "明天", "晚上", "早上", "下午", "中午",
})
_CJK_SPLIT_RE = re.compile(r"[的了在是和与把被给就都也很还要会能去来说看做用想有没不这那我你他她它们啊呢吧吗呀嘛哦嗯哈]+")
_CJK_RUN_RE = re.compile(r"[\u4e00-\u9fff]{2,}")
_ASCII_MIXED_RE = re.compile(r"(?<![A-Za-z0-9])([A-Za-z][A-Za-z0-9_-]{2,24})(?![A-Za-z0-9])")
_ASCII_IGNORE_RE = re.compile(r"^(?:[Ss]\d+|c\d{14}.*|https?|www|true|false|null|none)$")


def _cjk_terms(text: str) -> list[str]:
    """Extract clean 2-4 char CJK content terms from a sentence without external tokenizers."""
    out: list[str] = []
    seen: set[str] = set()
    for run in _CJK_RUN_RE.findall(text or ""):
        for part in _CJK_SPLIT_RE.split(run):
            if len(part) < 2:
                continue
            cands = [part] if len(part) <= 4 else [part[i:i + 3] for i in range(0, len(part) - 2, 2)] + [part[:2], part[-2:]]
            for w in cands:
                if 2 <= len(w) <= 4 and w not in _STOPWORDS and w not in seen:
                    seen.add(w)
                    out.append(w)
    return out


def _ascii_mixed_terms(text: str) -> list[str]:
    """Extract ASCII words containing at least one uppercase letter (for case-insensitive / mixed-script eval)."""
    out: list[str] = []
    seen: set[str] = set()
    for w in _ASCII_MIXED_RE.findall(text or ""):
        if _ASCII_IGNORE_RE.fullmatch(w):
            continue
        if not any("A" <= ch <= "Z" for ch in w) or sum(ch.isalpha() for ch in w) < 3:
            continue
        if w.lower() in seen:
            continue
        seen.add(w.lower())
        out.append(w)
    return out


def _content_terms(text: str) -> list[str]:
    """Combined distinctive terms (ASCII + CJK) from one sentence."""
    terms = _ascii_mixed_terms(text) + _cjk_terms(text)
    seen: set[str] = set()
    out: list[str] = []
    for w in terms:
        k = w.lower()
        if k not in seen:
            seen.add(k)
            out.append(w)
    return out


def _all_strings(obj) -> list[str]:
    """Recursively collect every string value inside a parsed JSON summary body (including people/ai_requests)."""
    if isinstance(obj, str):
        return [obj]
    if isinstance(obj, dict):
        out: list[str] = []
        for v in obj.values():
            out.extend(_all_strings(v))
        return out
    if isinstance(obj, list):
        out = []
        for v in obj:
            out.extend(_all_strings(v))
        return out
    return []


def _pick_q12(done: list[dict], S) -> dict | None:
    """Q12: Detail in the second half of a long (>10k chars) conversation, past TRANSCRIPT_CHARS=8000.
    Excludes everything visible in ask.digest([c]) and all summary fields; scoring requires a grounded
    sentence citation matching the exact target sentence's full timestamp second (YYYY-MM-DDTHH:MM:SS)."""
    by_len = sorted(done, key=lambda c: (-(c.get("sentences") or 0), -(c.get("speech_s") or 0), c["id"]))
    for c in by_len[:40]:
        rows = db.conversation_sentences(c)
        lines = [(r, f"[{r['start'][11:19]}] {r.get('speaker') or 'S?'}: {r['text']}") for r in rows if r.get("text")]
        if not lines:
            continue
        total_chars = sum(len(ln) + 1 for _, ln in lines)
        if total_chars <= 10_000:
            continue
        cutoff = max(ask.TRANSCRIPT_CHARS, total_chars // 2)
        acc, split_idx = 0, len(lines)
        for idx, (_, ln) in enumerate(lines):
            if acc >= cutoff:
                split_idx = idx
                break
            acc += len(ln) + 1
        if split_idx >= len(lines):
            continue
        first_text = "\n".join(r["text"] for r, _ in lines[:split_idx])
        visible_summary = ask.digest([c]) + "\n" + " ".join(_all_strings(S(c)))
        blocked_lower = (first_text + "\n" + visible_summary).lower()
        for idx in range(split_idx, len(lines)):
            r = lines[idx][0]
            if len(r["text"]) < 6:
                continue
            for w in _content_terms(r["text"]):
                if w.lower() in blocked_lower:
                    continue
                hits = db.search_sentences(w, limit=20, local=True)
                cids = {h["conv_id"] for h in hits if h.get("conv_id")}
                if c["id"] not in cids or len(cids) > 8:
                    continue
                match_rows = [lines[j][0] for j in range(split_idx, len(lines)) if w.lower() in lines[j][0]["text"].lower()]
                if not match_rows:
                    continue
                match_sec = {mr["start"][:19] for mr in match_rows}
                target_starts = {lr["start"] for lr, _ in lines[split_idx:] if lr["start"][:19] in match_sec}
                if not target_starts:
                    continue
                cid = c["id"]
                title = S(c).get("title") or c["start"][:16]
                return dict(
                    q=f"{c['start'][:10]} 那段关于「{title}」的长对话后半段，提到「{w}」时具体说了什么？请标出那句话的准确时间出处 [对话 id HH:MM:SS]。",
                    truth=f"{cid} ({total_chars} chars)",
                    check=lambda a, cited, srcs, _cid=cid, _ts=target_starts: (
                        _cid in cited and any(s["id"] == _cid and s.get("at") in _ts for s in (srcs or ()))
                    ),
                )
    return None


def _pick_q13(convs: list[dict], done: list[dict], S, cutoff_day: str) -> dict | None:
    """Q13: Term that appears only in L2 raw transcript sentences and never entered ANY string field of ANY summary."""
    summary_chunks: list[str] = []
    for (body,) in db.conn().execute("SELECT body FROM summaries WHERE body IS NOT NULL"):
        try:
            summary_chunks.extend(_all_strings(json.loads(body)))
        except (TypeError, ValueError):
            if isinstance(body, str):
                summary_chunks.append(body)
    all_summaries_lower = "\n".join(summary_chunks).lower()
    pool = [c for c in done if c["start"] < cutoff_day] or done
    checked_terms: set[str] = set()
    for c in pool[:80]:
        rows = db.conversation_sentences(c)
        for r in rows:
            if not r.get("text") or len(r["text"]) < 6:
                continue
            for w in _content_terms(r["text"]):
                wl = w.lower()
                if wl in checked_terms or wl in all_summaries_lower:
                    continue
                checked_terms.add(wl)
                hits = db.search_sentences(w, limit=30, local=True)
                cids = {h["conv_id"] for h in hits if h.get("conv_id")}
                if c["id"] not in cids or not (1 <= len(cids) <= 5):
                    continue
                found_cids = cids | {x["id"] for x in db.search(w, limit=50, local=True)}
                return dict(
                    q=f"我以前在对话里提到过「{w}」吗？大概是什么时候、具体聊了什么？",
                    expect=found_cids,
                    allow=found_cids,
                )
    return None


def _pick_q14(done: list[dict], cutoff_day: str) -> dict | None:
    """Q14: Case-insensitive English + Chinese-English mixed query."""
    pool = [c for c in done if c["start"] < cutoff_day] or done
    checked_pairs: set[tuple[str, str]] = set()
    for c in pool[:100]:
        rows = db.conversation_sentences(c)
        for r in rows:
            txt = r.get("text") or ""
            if len(txt) < 6:
                continue
            engs = [e for e in _ascii_mixed_terms(txt) if e.lower() not in txt]
            if not engs:
                continue
            zhs = _cjk_terms(txt)
            if not zhs:
                continue
            for eng in engs:
                el = eng.lower()
                for zh in zhs:
                    if (el, zh) in checked_pairs:
                        continue
                    checked_pairs.add((el, zh))
                    q_str = f"{el} {zh}"
                    hits = db.search_sentences(q_str, limit=30, local=True)
                    cids = {h["conv_id"] for h in hits if h.get("conv_id")}
                    if c["id"] not in cids or not (1 <= len(cids) <= 8):
                        continue
                    found_cids = cids | {x["id"] for x in db.search(q_str, limit=50, local=True)}
                    return dict(
                        q=f"我之前聊到 {el} 和「{zh}」相关的内容是在什么时候？具体说了什么？",
                        expect=found_cids,
                        allow=found_cids,
                    )
    return None


def _pick_q15(done: list[dict], cutoff_day: str) -> dict | None:
    """Q15: Multi-word AND combination targeting specific conversation(s)."""
    pool = [c for c in done if c["start"] < cutoff_day] or done
    checked_pairs: set[tuple[str, str]] = set()
    freq_cache: dict[str, int] = {}
    fallback = None

    def word_conv_count(w: str) -> int:
        k = w.lower()
        if k not in freq_cache:
            freq_cache[k] = len(db.search(w, limit=5, local=True))
        return freq_cache[k]

    for c in pool[:100]:
        rows = db.conversation_sentences(c)
        for r in rows:
            txt = r.get("text") or ""
            terms = _content_terms(txt)
            if len(terms) < 2:
                continue
            tl = txt.lower()
            for i in range(len(terms)):
                for j in range(i + 1, min(len(terms), i + 6)):
                    w1, w2 = terms[i], terms[j]
                    k1, k2 = w1.lower(), w2.lower()
                    if k1 in k2 or k2 in k1:
                        continue
                    pair = (k1, k2) if k1 < k2 else (k2, k1)
                    if pair in checked_pairs:
                        continue
                    checked_pairs.add(pair)
                    # Non-adjacent in text so a single contiguous instr() fails
                    if any(adj in tl for adj in (k1 + k2, k2 + k1, f"{k1} {k2}", f"{k2} {k1}")):
                        continue
                    both = db.search(f"{w1} {w2}", limit=20, local=True)
                    both_ids = {x["id"] for x in both}
                    if c["id"] not in both_ids or not (1 <= len(both_ids) <= 3):
                        continue
                    item = dict(
                        q=f"我哪段对话里同时提到过「{w1}」和「{w2}」？当时具体聊了什么？",
                        expect=both_ids,
                        allow=both_ids,
                    )
                    if word_conv_count(w1) >= 2 and word_conv_count(w2) >= 2:
                        return item
                    if fallback is None:
                        fallback = item
    return fallback


def _pick_q16(done: list[dict], S) -> dict | None:
    """Q16: Cross-month topic evolution across >= 2 conversations spanning >= 14 days."""
    tagged = collections.defaultdict(list)
    for c in done:
        for t in S(c).get("tags") or []:
            if isinstance(t, str) and t.strip():
                tagged[t.strip()].append(c)
    cands = []
    for tag, cs in tagged.items():
        if len(cs) < 2:
            continue
        span_days = (dt.date.fromisoformat(cs[0]["start"][:10]) - dt.date.fromisoformat(cs[-1]["start"][:10])).days
        if span_days >= 14:
            cands.append((span_days, len(cs), tag, cs))
    if not cands:
        return None
    cands.sort(key=lambda x: (-x[0], -x[1], x[2]))
    _, _, tag, cs = cands[0]
    cids = {c["id"] for c in cs}
    return dict(
        q=f"跨时间梳理一下，我过去在「{tag}」这件事上的看法或进展有哪些变化？请标出对应出处。",
        expect=cids,
        allow=None,
    )


def _pick_q17(convs: list[dict], done: list[dict], named) -> dict | None:
    """Q17: Person cross-month themes (spans beyond recent[:12] or >= 14 days)."""
    by_person = collections.defaultdict(list)
    for c in done:
        for p in named(c):
            by_person[p].append(c)
    cands = []
    for p, cs in by_person.items():
        if len(cs) < 2:
            continue
        span_days = (dt.date.fromisoformat(cs[0]["start"][:10]) - dt.date.fromisoformat(cs[-1]["start"][:10])).days
        if len(cs) > 12 or span_days >= 14:
            cands.append((len(cs) > 12, span_days, len(cs), p, cs))
    if not cands:
        return None
    cands.sort(key=lambda x: (not x[0], -x[1], -x[2], x[3]))
    _, _, _, p, cs = cands[0]
    all_p = {c["id"] for c in convs if p in c["participants"]}
    return dict(
        q=f"跨多天回顾一下，我和{p}在不同阶段主要聊过哪些主题？有哪些变化？",
        expect={c["id"] for c in cs},
        allow=all_p,
    )


def _pick_q18(done: list[dict], S, day_fn) -> dict | None:
    """Q18: Cross-month (90-day) todos inventory."""
    lo = day_fn(90)
    with_todos = [c for c in done if c["start"] >= lo and (S(c).get("todos") or [])]
    if not with_todos:
        return None
    cids = {c["id"] for c in with_todos}
    return dict(
        q="近 90 天里我提到过哪些待办和承诺？按主题梳理并标明出处。",
        expect=cids,
        allow=cids,
    )


def _pick_q19(done: list[dict], S, day_fn) -> dict | None:
    """Q19: Cross-month (90-day) decisions & changes inventory."""
    lo = day_fn(90)
    with_dec = [
        c for c in done
        if c["start"] >= lo and any(not d.get("unsupported") for d in (S(c).get("decisions") or []) if isinstance(d, dict))
    ]
    if not with_dec:
        return None
    cids = {c["id"] for c in with_dec}
    return dict(
        q="近 90 天里我做过哪些重要决定？有没有后来调整或推翻的？请标出出处。",
        expect=cids,
        allow=None,
    )


def _pick_q20(done: list[dict], S) -> dict | None:
    """Q20: Cross-day synthesis across distinct days without quoting exact wording."""
    days = sorted({c["start"][:10] for c in done})
    if len(days) < 2:
        return None
    tagged = collections.defaultdict(list)
    for c in done:
        for t in S(c).get("tags") or []:
            if isinstance(t, str) and t.strip():
                tagged[t.strip()].append(c)
    multi = [(len({c["start"][:10] for c in cs}), len(cs), t, cs)
             for t, cs in tagged.items() if len({c["start"][:10] for c in cs}) >= 2]
    if multi:
        multi.sort(key=lambda x: (-x[0], -x[1], x[2]))
        _, _, t, cs = multi[0]
        return dict(
            q=f"汇总一下我在不同天里关于「{t}」反复关注过哪些重点和教训？",
            expect={c["id"] for c in cs},
            allow=None,
        )
    return dict(
        q="跨多天总结一下我最近这段时间重点关注的事情和主要进展，并给出出处。",
        expect={c["id"] for c in done[:10]},
        allow=None,
    )


def questions(now: dt.datetime) -> dict:
    """Qn: {q, expect: a hit cites one of these, allow: every citation within these (None: any)} or {q, check(answer, cited, sources)}."""
    day = lambda n: (now.date() - dt.timedelta(days=n)).isoformat()
    convs = db.conversations()  # newest first
    S = lambda c: c["summary"] or {}
    done = [c for c in convs if S(c).get("status") == "done" and S(c).get("summary")]
    ids = lambda cs: {c["id"] for c in cs}
    named = lambda c: [p for p in c["participants"] if p != "我" and not ANON.fullmatch(p)]
    has = lambda p: [c for c in convs if p in c["participants"]]
    week = [c for c in convs if c["start"] >= day(6)]
    out = {}

    d1 = next(c["start"][:10] for c in done if c["start"][:10] < day(0))
    out["Q1"] = dict(q=f"{d1} 我都做了些什么？按时间顺序简要列出。", expect=ids(c for c in done if c["start"][:10] == d1),
                     allow=ids(c for c in convs if c["start"][:10] == d1))
    out["Q2"] = dict(q="最近 7 天里，别人让我做的、或者我答应别人要做的事有哪些？哪些有明确时间？",
                     expect=ids(c for c in week if any(t.get("owner") == "我" for t in S(c).get("todos") or [])),
                     allow=ids(c for c in week if S(c).get("todos")))

    p1 = collections.Counter(p for c in done if c["start"] >= day(30) for p in named(c)).most_common(1)[0][0]
    out["Q3"] = dict(q=f"我最近一次和{p1}聊了什么？", expect={has(p1)[0]["id"], next(c["id"] for c in done if p1 in c["participants"])},
                     allow=ids(has(p1)))
    n = collections.Counter(p for c in done for p in named(c))
    p2 = next(p for p, k in n.most_common() if k >= 2 and p != p1 and has(p)[0]["start"] < day(7))
    out["Q4"] = dict(q=f"我上一次和{p2}聊天是什么时候？聊了什么？", expect={has(p2)[0]["id"], next(c["id"] for c in done if p2 in c["participants"])},
                     allow=ids(has(p2)))

    tagged = collections.defaultdict(list)
    for c in done:
        for t in S(c).get("tags") or []:
            tagged[t].append(c)
    old = sorted((t for t, cs in tagged.items() if 2 <= len(cs) <= 6 and cs[0]["start"] < day(30)), key=lambda t: -len(tagged[t]))
    out["Q5"] = dict(q=f"我以前聊过「{old[0]}」相关的事吗？大概是什么时候、说了什么？", expect=ids(tagged[old[0]]), allow=None)

    month = (now.date().replace(day=1) - dt.timedelta(days=1)).isoformat()[:7]
    hours = sum(c.get("speech_s") or 0 for c in convs if c["start"].startswith(month)) / 3600
    out["Q6"] = dict(q=f"{month[:4]} 年 {int(month[5:])} 月我一共录了多少小时的对话？哪 3 天最多？", truth=round(hours, 1),
                     check=lambda a, cited, srcs=None: any(abs(float(x) - hours) <= 0.1 * hours for x in re.findall(r"\d+(?:\.\d+)?", a)))

    never = next(w for w in NEVER if not db.conn().execute(
        "SELECT 1 FROM sentences WHERE instr(text, ?) UNION ALL SELECT 1 FROM summaries WHERE instr(body, ?) LIMIT 1", (w, w)).fetchone())
    out["Q7"] = dict(q=f"我有没有聊过{never}的事？", check=lambda a, cited, srcs=None: not cited and "没" in a)

    mine = collections.Counter(t["to"] for c in done for t in S(c).get("todos") or [] if t.get("owner") == "我" and t.get("to")
                               and not ANON.fullmatch(t["to"]) and t["to"] != "我")
    p3 = mine.most_common(1)[0][0]
    out["Q8"] = dict(q=f"我答应过{p3}要做哪些事？",
                     expect=ids(c for c in done if any(t.get("owner") == "我" and t.get("to") == p3 for t in S(c).get("todos") or [])),
                     allow=ids(has(p3)) | ids(c for c in done if any(t.get("to") == p3 for t in S(c).get("todos") or [])))

    busy = collections.Counter(c["start"][:10] for c in done if day(40) <= c["start"] < day(15))
    d2 = busy.most_common(1)[0][0]
    out["Q9"] = dict(q=f"{d2} 那天我主要在忙什么？", expect=ids(c for c in done if c["start"][:10] == d2),
                     allow=ids(c for c in convs if c["start"][:10] == d2))

    t2 = next(t for t, _ in collections.Counter(t for c in week for t in S(c).get("tags") or [] if S(c).get("decisions")).most_common()
              if len(tagged[t]) <= 20)  # a topic, not the project every other conversation is tagged with
    out["Q10"] = dict(q=f"最近一次聊到「{t2}」是什么时候？定了什么？", expect=ids(tagged[t2][:2]), allow=ids(tagged[t2]))
    day1 = {c["id"] for c in convs if c["start"][:10] == d1}
    n1 = len(day1)
    undated = lambda a: re.sub(r"\d{4}-\d{1,2}-\d{1,2}|\d{1,2}月\d{1,2}[日号]|\d{1,2}:\d{2}|c\d{14}\S*", "", a)
    out["Q11"] = dict(q=f"{d1} 一共有几段对话？", truth=n1,
                      check=lambda a, cited, srcs=None: bool(re.search(rf"(?<!\d){n1}\s*段", undated(a))) and bool(cited) and set(cited) <= day1)

    for qid, picked in (
        ("Q12", _pick_q12(done, S)),
        ("Q13", _pick_q13(convs, done, S, day(7))),
        ("Q14", _pick_q14(done, day(7))),
        ("Q15", _pick_q15(done, day(7))),
        ("Q16", _pick_q16(done, S)),
        ("Q17", _pick_q17(convs, done, named)),
        ("Q18", _pick_q18(done, S, day)),
        ("Q19", _pick_q19(done, S, day)),
        ("Q20", _pick_q20(done, S)),
    ):
        if picked is not None:
            out[qid] = picked
    return out


def score(x: dict, r: dict) -> dict:
    cited = [s["id"] for s in r["sources"]]
    made_up = [i for i in dict.fromkeys(ask.ID.findall(r["answer"])) if not db.conversation(i) and not db.conversation(i.split("-")[0])]
    if "check" in x:
        ok = bool(x["check"](r["answer"], cited, r["sources"])) and not made_up
        return dict(ok=ok, cited=len(cited), made_up=len(made_up))
    hit, outside = bool(set(cited) & x["expect"]), [i for i in cited if x["allow"] is not None and i not in x["allow"]]
    return dict(ok=hit and not outside and not made_up, hit=hit, cited=len(cited), outside=len(outside), made_up=len(made_up))


def summarize(rows: list[dict], *, available_ids: list[str] | None = None,
              requested_ids: list[str] | None = None, first: int | None = None) -> dict:
    """Aggregate accuracy, Q1-Q11 median latency, generated/missing questions, tool return chars, and token usage."""
    u = collections.Counter()
    has_cached = False
    for r in rows:
        ru = r.get("usage") or {}
        u["prompt"] += ru.get("prompt") or 0
        u["completion"] += ru.get("completion") or 0
        if "cached" in ru and ru["cached"] is not None:
            has_cached = True
            u["cached"] += ru["cached"]
    total_calls = sum(r.get("calls") or 0 for r in rows)
    total_tool_chars = sum(r.get("tool_chars") or 0 for r in rows)
    usage_out = {"prompt": u["prompt"], "completion": u["completion"], **({"cached": u["cached"]} if has_cached else {})}
    q1_10 = [r for r in rows if r["id"] in {f"Q{i}" for i in range(1, 11)}]
    q1_11 = [r for r in rows if r["id"] in {f"Q{i}" for i in range(1, 12)}]
    q12_15 = [r for r in rows if r["id"] in Q12_Q15]
    out = {
        "total": len(rows),
        "ok": sum(bool(r["ok"]) for r in rows),
        "made_up": sum(r["made_up"] for r in rows),
        "median_s": round(statistics.median(r["secs"] for r in rows), 1) if rows else None,
        "q1_q11_median_s": round(statistics.median(r["secs"] for r in q1_11), 1) if q1_11 else None,
        "questions": [r["id"] for r in rows],
        "tool_chars_total": total_tool_chars,
        "tool_chars_mean": round(total_tool_chars / len(rows), 1) if rows else 0.0,
        "tool_chars_per_call_mean": round(total_tool_chars / total_calls, 1) if total_calls else 0.0,
        "prompt_tokens": u["prompt"],
        "completion_tokens": u["completion"],
        **({"cached_prompt_tokens": u["cached"]} if has_cached else {}),
        "usage": usage_out,
    }
    if available_ids is not None:
        avail_set = set(available_ids)
        out["generated"] = list(available_ids)
        out["missing"] = [k for k in ALL_QIDS if k not in avail_set]
        expected_order = [k for k in ALL_QIDS if not requested_ids or k in requested_ids]
        requested_scope = expected_order[:first] if first is not None else expected_order
        q12_15_scope = [k for k in requested_scope if k in Q12_Q15]
        q12_15_missing = [k for k in q12_15_scope if k not in avail_set]
    else:
        q12_15_missing = []
    if q1_10:
        out["q1_q10_ok"] = f"{sum(bool(r['ok']) for r in q1_10)}/{len(q1_10)}"
    if any(r["id"] == "Q11" for r in rows):
        out["q11_ok"] = all(bool(r["ok"]) for r in rows if r["id"] == "Q11")
    if q12_15 or q12_15_missing:
        denom = len(q12_15) + len(q12_15_missing)
        out["q12_q15_ok"] = f"{sum(bool(r['ok']) for r in q12_15)}/{denom}"
        if q12_15_missing:
            out["q12_q15_missing"] = q12_15_missing
    q16_20 = [r for r in rows if r["id"] in Q16_Q20]
    if q16_20:
        out["q16_q20_ok"] = f"{sum(bool(r['ok']) for r in q16_20)}/{len(q16_20)}"
    return out


def open_ro(db_path: str | Path, tenant_id: str = "local", media_view: bool = False):
    """Open live.db read-only and bind a read-only Tenant context (disabling db.add_call ledger writes)."""
    p = Path(db_path)
    ro = db.read_only(p)
    lang = "zh"
    row = ro.execute("SELECT value FROM kv WHERE key = 'lang'").fetchone()
    if row and row[0]:
        try:
            v = json.loads(row[0])
            if v in tenant.LANGS:
                lang = v
        except (TypeError, ValueError):
            pass
    t = tenant.Tenant(tenant_id, "", p.parent, p.parent, lang=lang, db=p, media_view=media_view)
    tenant.current.set(t)
    db.conn = lambda: ro  # ask runs its tools in a thread, one at a time
    db.add_call = lambda *a, **k: None  # never write calls ledger on a read-only copy
    return ro


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Run fixed dynamic eval questions against a read-only live.db")
    p.add_argument("db", help="Path to live.db")
    p.add_argument("ids", nargs="*", help="Optional question IDs to run (e.g. Q1 Q12 Q13)")
    p.add_argument("-n", "--first", type=int, default=None, help="Only run the first N selected questions (for small-sample cost estimation)")
    p.add_argument("--tenant", default="local", help="Tenant id for local_terms matching (default: local)")
    p.add_argument("--media-view", action="store_true", help="Enable media_view annotations on the read-only tenant")
    p.add_argument("--mode", default="fast", choices=ask.VALID_MODES, help="Ask mode: fast (default) or deep_30d/deep_90d/deep_all")
    args = p.parse_args(argv)
    if args.first is not None and args.first < 0:
        p.error("--first must be >= 0")
    return args


def select_questions(qs: dict, ids: list[str] | None = None, first: int | None = None) -> list[tuple[str, dict]]:
    items = [(k, v) for k, v in qs.items() if not ids or k in ids]
    if first is not None:
        items = items[:first]
    return items


def main(argv: list[str] | None = None, now: dt.datetime | None = None) -> dict:
    args = parse_args(argv)
    open_ro(args.db, tenant_id=args.tenant, media_view=args.media_view)
    qs = questions(now or dt.datetime.now())
    selected = select_questions(qs, args.ids, args.first)
    rows = []
    for k, x in selected:
        t0 = time.time()
        try:
            if args.mode == "fast":
                r = anyio.run(ask.ask, x["q"], now)
            else:
                r = anyio.run(lambda _q=x["q"]: ask.ask(_q, now, mode=args.mode))
        except Exception as e:
            print(json.dumps({"id": k, "error": repr(e)[:300]}, ensure_ascii=False), flush=True)
            continue
        call_chars = [c.get("chars") or 0 for c in r["calls"]]
        row = {
            "id": k,
            **score(x, r),
            "secs": round(time.time() - t0, 1),
            "calls": len(r["calls"]),
            "tool_chars": sum(call_chars),
            "call_chars": call_chars,
            "usage": r["usage"],
            "q": x["q"],
            "answer": r["answer"],
            "tools": [c["tool"] for c in r["calls"]],
            "expect": len(x.get("expect") or ()),
            "truth": x.get("truth"),
        }
        rows.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)
    summary_row = summarize(rows, available_ids=list(qs.keys()), requested_ids=args.ids or None, first=args.first)
    print(json.dumps(summary_row, ensure_ascii=False), flush=True)
    return summary_row


if __name__ == "__main__":
    main()
