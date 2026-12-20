"""Opt-in, local search spellings. Never a source of ASR or prompt vocabulary."""
import json
import os
import re
import time

from alldayrec import tenant

SEEDS = ("AllDayRec", "TestFlight")
TRUSTED = """USB WiFi macOS GitHub GitLab Linux Windows Android iOS Docker Kubernetes
Python JavaScript TypeScript Redis SQLite MySQL PostgreSQL ClickHouse API SDK SSH HTTP HTTPS
PCB NAS VPN GPT ChatGPT OpenAI Claude Codex MCP Chrome iPhone iPad MacBook Obsidian
录音豆 麦克风 大模型 语音识别 服务器 电路板 蓝牙 声纹 热词 转写 固件 灵动岛""".split()


def enabled():
    return tenant.T().id in {s.strip() for s in os.getenv("LOCAL_TERMS_TENANTS", "").split(",") if s.strip()}


def seeds():
    try:
        custom = json.loads(os.getenv("LOCAL_TERMS_SEEDS", "{}"))
    except ValueError:
        custom = {}
    words = custom.get(tenant.T().id) if isinstance(custom, dict) else None
    return {w.lower(): w for w in [*SEEDS, *(words[:50] if isinstance(words, list) else [])]
            if isinstance(w, str) and re.fullmatch("[A-Za-z一-鿿][A-Za-z0-9一-鿿]{1,29}", w)}


def pattern(word, *, left_boundary=True):
    # Only validated alphanumerics. Require whole ASCII tokens but allow adjacent Chinese.
    left = r"(?<![a-z0-9])" if left_boundary and word[0].isascii() else ""
    right = r"(?![a-z0-9])" if word[-1].isascii() else ""
    return left + r"[ -]*".join(word) + right


def key(text):
    return text.replace(" ", "").replace("-", "").lower()


def counts(c):
    t = tenant.T()
    with t.local_terms_lock:
        if time.monotonic() < t.local_terms_until:
            return t.local_terms
        days = {w.lower(): set() for w in TRUSTED}
        # Check the ASCII boundary once per position, not once per spelling.
        latin = "|".join(pattern(w, left_boundary=False) for w in days if w.isascii())
        other = "|".join(pattern(w) for w in days if not w.isascii())
        rx = re.compile(rf"(?<![a-z0-9])(?:{latin})|{other}", re.I | re.ASCII)
        # One SQLite/Python handoff per day. A newline cannot join two sentences
        # into a spelling (only spaces and hyphens are allowed between letters).
        for date, text in c.execute("""
                SELECT substr(start, 1, 10), group_concat(text, char(10))
                FROM (SELECT start, text, music FROM sentences ORDER BY start DESC LIMIT 30000)
                WHERE text IS NOT NULL AND NOT coalesce(music, 0)
                GROUP BY substr(start, 1, 10)"""):
            for match in rx.finditer(text):
                days[key(match[0])].add(date)
        t.local_terms = {w: len(d) for w, d in days.items()}
        t.local_terms_until = time.monotonic() + 600
        return t.local_terms


def entries(c, ignored):
    fixed = seeds()
    found = counts(c)
    recent = {w.lower(): w for w in TRUSTED if found[w.lower()] >= 3 and w.lower() not in fixed}
    return [{"word": w, "seed": k in fixed, "days": found.get(k, 0), "ignored": k in ignored}
            for k, w in (fixed | recent).items()]


def query(c, q, ignored):
    k = key(q)
    if k not in ignored and (k in seeds() or (k in {w.lower() for w in TRUSTED} and counts(c)[k] >= 3)):
        return pattern(k)
    return None


def matches(text, regex):
    return isinstance(text, str) and re.search(regex, text, re.I | re.ASCII) is not None


def metadata(fields, regex):
    def match(value):
        if isinstance(value, dict):
            return any(map(match, value.values()))
        if isinstance(value, list):
            return any(map(match, value))
        return matches(value, regex)
    return match(fields)
