"""AssemblyAI Universal-2 batch ASR provider tests against httpx2.MockTransport (zero external network)."""
import io
import json
import sys
import urllib.error
import wave

import anyio
import httpx2
import numpy as np
import pytest

from alldayrec import asr
from alldayrec import assemblyai_asr
from alldayrec import db
from alldayrec import infer
from alldayrec import net
from alldayrec import server
from alldayrec import transcript
from alldayrec.segmenter import SR


def mock(monkeypatch, handler):
    monkeypatch.setattr(net, "TRANSPORT", httpx2.MockTransport(handler))


@pytest.fixture
def fast_aai(monkeypatch):
    """Fast polling/retry intervals and a clean env for AssemblyAI tests."""
    monkeypatch.setattr(assemblyai_asr, "POLL_S", 0.0)
    monkeypatch.setattr(assemblyai_asr, "POLL_MAX_S", 0.0)
    monkeypatch.setattr(assemblyai_asr, "RETRY_BASE_S", 0.0)
    monkeypatch.setattr(assemblyai_asr, "RETRY_MAX_S", 0.0)
    monkeypatch.setattr(assemblyai_asr, "WAIT_S", 10.0)
    monkeypatch.setattr(assemblyai_asr, "MAX_RETRIES", 2)
    monkeypatch.setattr(asr, "refused_at", {})
    monkeypatch.setattr(asr, "REJECTED", {})
    for k in (
        "ASSEMBLYAI_BASE_URL",
        "ASSEMBLYAI_SPEECH_MODEL",
        "ASSEMBLYAI_LANGUAGE",
        "ASSEMBLYAI_SPEAKER_LABELS",
    ):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("ASSEMBLYAI_API_KEY", "aai-test")


@pytest.fixture
def store(tmp_path):
    return db.open_db(tmp_path / "t.db")


def _sample_audio(seconds: float = 4.0) -> np.ndarray:
    return (np.sin(np.arange(int(SR * seconds)) / 5) * 3000).astype(np.int16)


def test_upload_poll_and_multilingual_utterances(monkeypatch, fast_aai, store):
    """Normal zh/en multi-speaker flow: WAV upload -> POST /v2/transcript -> queued -> processing -> completed,
    with exact speaker labels, ms timestamps, and word boundaries valid for transcript._word_bounds."""
    seen = []
    submitted = []
    polls = [
        {"id": "tr-1", "status": "queued"},
        {"id": "tr-1", "status": "processing"},
        {
            "id": "tr-1",
            "status": "completed",
            "text": "你好，今天我们讨论 GitHub PR。 Sounds good, let's ship it.",
            "utterances": [
                {
                    "speaker": "A",
                    "start": 120,
                    "end": 1850,
                    "text": "你好，今天我们讨论 GitHub PR。",
                    "words": [
                        {"text": "你好，", "start": 120, "end": 480, "speaker": "A"},
                        {"text": "今天我们讨论", "start": 500, "end": 1100, "speaker": "A"},
                        {"text": "GitHub", "start": 1150, "end": 1520, "speaker": "A"},
                        {"text": "PR。", "start": 1560, "end": 1850, "speaker": "A"},
                    ],
                },
                {
                    "speaker": "B",
                    "start": 2000,
                    "end": 3600,
                    "text": "Sounds good, let's ship it.",
                    "words": [
                        {"text": "Sounds", "start": 2000, "end": 2300, "speaker": "B"},
                        {"text": "good,", "start": 2350, "end": 2650, "speaker": "B"},
                        {"text": "let's", "start": 2700, "end": 2950, "speaker": "B"},
                        {"text": "ship", "start": 3000, "end": 3250, "speaker": "B"},
                        {"text": "it.", "start": 3300, "end": 3600, "speaker": "B"},
                    ],
                },
                {"speaker": "A", "start": 3700, "end": 3800, "text": "   ", "words": []},
            ],
        },
    ]

    def handler(req):
        seen.append((req.method, str(req.url)))
        # AssemblyAI REST v2 uses raw API key in Authorization header (no Bearer prefix).
        assert req.headers["authorization"] == "aai-test"
        if req.url.path == "/v2/upload":
            assert req.headers["content-type"] == "application/octet-stream"
            assert req.content[:4] == b"RIFF"
            with wave.open(io.BytesIO(req.content), "rb") as w:
                assert (w.getnchannels(), w.getsampwidth(), w.getframerate()) == (1, 2, SR)
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/u1"})
        if req.method == "POST" and req.url.path == "/v2/transcript":
            body = json.loads(req.content)
            submitted.append(body)
            return httpx2.Response(200, json={"id": "tr-1", "status": "queued"})
        if req.method == "GET" and req.url.path == "/v2/transcript/tr-1":
            return httpx2.Response(200, json=polls.pop(0))
        raise AssertionError(f"unexpected request: {req.method} {req.url}")

    mock(monkeypatch, handler)
    x = _sample_audio(4.0)
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 0.0)
    segs = anyio.run(asr.engine_segs, x, [], None, "assemblyai")

    assert seen == [
        ("POST", "https://api.assemblyai.com/v2/upload"),
        ("POST", "https://api.assemblyai.com/v2/transcript"),
        ("GET", "https://api.assemblyai.com/v2/transcript/tr-1"),
        ("GET", "https://api.assemblyai.com/v2/transcript/tr-1"),
        ("GET", "https://api.assemblyai.com/v2/transcript/tr-1"),
    ]
    assert submitted == [{
        "audio_url": "https://cdn.assemblyai.com/upload/u1",
        "speech_models": ["universal-2"],
        "speaker_labels": True,
        "punctuate": True,
        "format_text": True,
        "language_detection": True,
    }]
    assert len(segs) == 2
    assert segs[0]["speaker"] == "SPEAKER_A"
    assert (segs[0]["start_ms"], segs[0]["end_ms"]) == (120, 1850)
    assert segs[0]["text"] == "你好，今天我们讨论 GitHub PR。"
    assert segs[0]["engine"] == "assemblyai"
    assert "".join(w["text"] for w in segs[0]["words"]) == segs[0]["text"]
    assert transcript._word_bounds(segs[0], 4000) == [(120, 480), (500, 1100), (1150, 1520), (1560, 1850)]

    assert segs[1]["speaker"] == "SPEAKER_B"
    assert (segs[1]["start_ms"], segs[1]["end_ms"]) == (2000, 3600)
    assert segs[1]["text"] == "Sounds good, let's ship it."
    assert "".join(w["text"] for w in segs[1]["words"]) == segs[1]["text"]
    assert transcript._word_bounds(segs[1], 4000) == [
        (2000, 2300), (2350, 2650), (2700, 2950), (3000, 3250), (3300, 3600)
    ]


def test_silent_and_empty_audio_handling(monkeypatch, fast_aai):
    """Empty input skips network; silent completed responses return [] without crashing;
    missing utterances gracefully degrades to words or full text."""
    calls = []

    def handler(req):
        calls.append(req.url.path)
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/s1"})
        if req.method == "POST":
            return httpx2.Response(200, json={"id": "tr-silent", "status": "queued"})
        return httpx2.Response(200, json={"id": "tr-silent", "status": "completed", "text": "", "words": [], "utterances": None})

    mock(monkeypatch, handler)
    # 0-sample array makes no HTTP calls
    assert anyio.run(assemblyai_asr.transcribe, np.zeros(0, np.int16)) == []
    assert calls == []

    # Silent audio returns []
    assert anyio.run(assemblyai_asr.transcribe, np.zeros(SR, np.int16)) == []
    assert calls == ["/v2/upload", "/v2/transcript", "/v2/transcript/tr-silent"]

    # Utterances absent, text-only fallback
    text_only = assemblyai_asr.sentences({"status": "completed", "text": "Only text.", "utterances": None, "words": [], "audio_duration": 2.5})
    assert text_only == [{"start_ms": 0, "end_ms": 2500, "text": "Only text.", "speaker": None}]

    # Utterances absent, words present (splits on punctuation & preserves word bounds)
    words_only = assemblyai_asr.sentences({
        "status": "completed",
        "text": "Hello world. Next line?",
        "utterances": None,
        "words": [
            {"text": "Hello", "start": 100, "end": 400, "speaker": None},
            {"text": "world.", "start": 450, "end": 900, "speaker": None},
            {"text": "Next", "start": 1100, "end": 1400, "speaker": None},
            {"text": "line?", "start": 1450, "end": 1800, "speaker": None},
        ],
    })
    assert [(g["start_ms"], g["end_ms"], g["text"], g["speaker"]) for g in words_only] == [
        (100, 900, "Hello world.", None),
        (1100, 1800, "Next line?", None),
    ]
    for g in words_only:
        assert transcript._word_bounds(g, 3000) is not None


def test_transient_429_5xx_retries_and_fallback(monkeypatch, fast_aai, store):
    """429 and 5xx are retried up to MAX_RETRIES; transient recovery succeeds;
    exhausting retries triggers ENGINE_FALLBACK."""
    # Case 1: 429 then 503 on upload, 502 on poll -> recovers and succeeds
    outcomes = [
        httpx2.Response(429, headers={"Retry-After": "0"}, text="rate limited"),
        httpx2.Response(503, text="unavailable"),
        httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/r1"}),
        httpx2.Response(200, json={"id": "tr-r1", "status": "processing"}),
        httpx2.Response(502, text="bad gateway"),
        httpx2.Response(200, json={
            "id": "tr-r1",
            "status": "completed",
            "text": "Recovered.",
            "utterances": [{"speaker": "A", "start": 0, "end": 600, "text": "Recovered.", "words": []}],
        }),
    ]
    mock(monkeypatch, lambda req: outcomes.pop(0))
    segs = anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert not outcomes
    assert [(s["speaker"], s["text"]) for s in segs] == [("SPEAKER_A", "Recovered.")]

    # Case 2: Transport jitter recovers
    net_tries = []

    def jitter(req):
        net_tries.append(req.url.path)
        if len(net_tries) == 1:
            raise httpx2.ConnectError("transient reset", request=req)
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/r2"})
        if req.method == "POST":
            return httpx2.Response(200, json={"id": "tr-r2", "status": "completed", "text": "ok", "utterances": []})
        raise AssertionError("unexpected")

    mock(monkeypatch, jitter)
    assert anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))[0]["text"] == "ok"
    assert net_tries == ["/v2/upload", "/v2/upload", "/v2/transcript"]

    # Case 3: Exhausted 429 retries -> triggers ENGINE_FALLBACK
    attempts = []

    def always_429(req):
        attempts.append(req.url.path)
        return httpx2.Response(429, headers={"Retry-After": "0"}, text="slow down")

    async def fallback_provider(x, partial=None):
        return [{"start_ms": 0, "end_ms": 500, "text": "from fallback", "speaker": "SPEAKER_0"}]

    mock(monkeypatch, always_429)
    monkeypatch.setattr(asr, "PROVIDERS", {**asr.PROVIDERS, "backup": fallback_provider})
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "backup")
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 0.0)
    out = anyio.run(asr.engine_segs, _sample_audio(1.0), [], None, "assemblyai")
    assert len(attempts) == assemblyai_asr.MAX_RETRIES + 1
    assert out[0]["engine"] == "backup" and out[0]["text"] == "from fallback" and "429" in out[0]["fallback"]

    # Case 4: Exhausted 5xx retries -> triggers ENGINE_FALLBACK
    attempts.clear()
    mock(monkeypatch, lambda req: attempts.append(req.url.path) or httpx2.Response(503, text="down"))
    out5 = anyio.run(asr.engine_segs, _sample_audio(1.0), [], None, "assemblyai")
    assert len(attempts) == assemblyai_asr.MAX_RETRIES + 1
    assert out5[0]["engine"] == "backup" and "503" in out5[0]["fallback"]


@pytest.mark.parametrize("code", [400, 401, 403])
def test_non_retryable_4xx_fails_immediately_without_leaking_key(monkeypatch, fast_aai, code):
    """400/401/403 fail immediately (1 attempt) and never echo ASSEMBLYAI_API_KEY."""
    sentinel = "fake-credential-value-998877"
    monkeypatch.setenv("ASSEMBLYAI_API_KEY", sentinel)
    attempts = []

    def handler(req):
        attempts.append(req.url.path)
        return httpx2.Response(code, text=f"rejected credential {sentinel}")

    mock(monkeypatch, handler)
    with pytest.raises(urllib.error.HTTPError) as exc:
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert exc.value.code == code
    assert len(attempts) == 1
    assert sentinel not in str(exc.value)
    assert sentinel not in exc.value.read().decode("utf-8", errors="replace")


def test_error_status_timeout_and_missing_key(monkeypatch, fast_aai, store):
    """status=='error', polling timeout, and missing ASSEMBLYAI_API_KEY all fail cleanly without leaking key."""
    sentinel = "fake-credential-value-554433"
    monkeypatch.setenv("ASSEMBLYAI_API_KEY", sentinel)

    # status == "error" with echoed key -> sanitized RuntimeError
    def err_handler(req):
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/e1"})
        if req.method == "POST":
            return httpx2.Response(200, json={"id": "tr-err", "status": "queued"})
        return httpx2.Response(200, json={"id": "tr-err", "status": "error", "error": f"bad audio for {sentinel}"})

    mock(monkeypatch, err_handler)
    with pytest.raises(RuntimeError) as exc:
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert "assemblyai transcript error" in str(exc.value)
    assert "[REDACTED]" in str(exc.value)
    assert sentinel not in str(exc.value)

    # Polling timeout
    monkeypatch.setattr(assemblyai_asr, "POLL_S", 0.01)
    monkeypatch.setattr(assemblyai_asr, "POLL_MAX_S", 0.01)
    monkeypatch.setattr(assemblyai_asr, "WAIT_S", 0.03)

    def stuck_handler(req):
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/t1"})
        if req.method == "POST":
            return httpx2.Response(200, json={"id": "tr-stuck", "status": "queued"})
        return httpx2.Response(200, json={"id": "tr-stuck", "status": "processing"})

    mock(monkeypatch, stuck_handler)
    with pytest.raises(TimeoutError, match="assemblyai transcript tr-stuck"):
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))

    # Missing ASSEMBLYAI_API_KEY
    monkeypatch.delenv("ASSEMBLYAI_API_KEY", raising=False)
    with pytest.raises(RuntimeError, match="ASSEMBLYAI_API_KEY is not set"):
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))


def test_custom_base_url_model_language_and_speaker_labels_off(monkeypatch, fast_aai):
    """Custom ASSEMBLYAI_BASE_URL (EU/proxy), ASSEMBLYAI_SPEECH_MODEL, ASSEMBLYAI_LANGUAGE,
    and ASSEMBLYAI_SPEAKER_LABELS=0."""
    monkeypatch.setenv("ASSEMBLYAI_BASE_URL", "https://api.eu.assemblyai.com/")
    monkeypatch.setenv("ASSEMBLYAI_SPEECH_MODEL", "assemblyai-stt-3-7, universal-2")
    monkeypatch.setenv("ASSEMBLYAI_LANGUAGE", "zh")
    monkeypatch.setenv("ASSEMBLYAI_SPEAKER_LABELS", "0")

    urls = []
    bodies = []

    def handler(req):
        urls.append(str(req.url))
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.eu.assemblyai.com/upload/eu1"})
        if req.method == "POST":
            bodies.append(json.loads(req.content))
            return httpx2.Response(200, json={"id": "tr-eu", "status": "processing"})
        return httpx2.Response(200, json={
            "id": "tr-eu",
            "status": "completed",
            "text": "你好。",
            "utterances": None,
            "words": [{"text": "你好。", "start": 50, "end": 450, "speaker": None}],
        })

    mock(monkeypatch, handler)
    segs = anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert urls == [
        "https://api.eu.assemblyai.com/v2/upload",
        "https://api.eu.assemblyai.com/v2/transcript",
        "https://api.eu.assemblyai.com/v2/transcript/tr-eu",
    ]
    assert bodies == [{
        "audio_url": "https://cdn.eu.assemblyai.com/upload/eu1",
        "speech_models": ["assemblyai-stt-3-7", "universal-2"],
        "speaker_labels": False,
        "punctuate": True,
        "format_text": True,
        "language_code": "zh",
    }]
    assert "language_detection" not in bodies[0]
    assert segs == [{
        "start_ms": 50,
        "end_ms": 450,
        "text": "你好。",
        "speaker": None,
        "words": [{"start_ms": 50, "end_ms": 450, "text": "你好。"}],
    }]


def test_hotwords_and_refusal_recovery(monkeypatch, fast_aai, store):
    """asr.assemblyai sends tenant hotwords via keyterms_prompt and falls back without them on 400."""
    monkeypatch.setattr(db, "HOTWORDS_S", 0)
    db.conn().execute("INSERT INTO terms VALUES (?, '2026-11-04')", ("AllDayRec",))
    db.conn().execute("INSERT INTO terms VALUES (?, '2026-11-03')", ("one two three four five six seven",))
    sent = []

    def handler(req):
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/h1"})
        if req.method == "POST":
            body = json.loads(req.content)
            sent.append(body)
            if "keyterms_prompt" in body:
                return httpx2.Response(400, json={"error": "keyterms_prompt rejected"})
            return httpx2.Response(200, json={"id": "tr-h1", "status": "completed", "text": "", "utterances": []})
        raise AssertionError("unexpected poll")

    mock(monkeypatch, handler)
    assert anyio.run(asr.assemblyai, _sample_audio(1.0)) == []
    assert sent[0]["keyterms_prompt"] == ["AllDayRec"]
    assert "keyterms_prompt" not in sent[1]
    assert asr.REJECTED == {"assemblyai": 1}


def test_server_main_validates_assemblyai_key(monkeypatch):
    """server.main() registers assemblyai in ENGINE/ENGINE_FALLBACK and checks ASSEMBLYAI_API_KEY."""
    class Started(Exception):
        pass

    monkeypatch.setattr(infer, "fetch", lambda *a, **kw: (_ for _ in ()).throw(Started()))
    monkeypatch.setattr(sys, "argv", ["alldayrec"])
    for k in ("DASHSCOPE_API_KEY", "STEPFUN_API_KEY", "VOLC_ASR_KEY", "ASSEMBLYAI_API_KEY"):
        monkeypatch.delenv(k, raising=False)
    for k in ("LLM_BASE_URL", "LLM_API_KEY", "LLM_MODEL"):
        monkeypatch.setenv(k, "x")
    monkeypatch.setattr(asr, "ENGINE", "assemblyai")
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "assemblyai")
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "")

    with pytest.raises(SystemExit, match="not set: ASSEMBLYAI_API_KEY"):
        server.main()

    monkeypatch.setenv("ASSEMBLYAI_API_KEY", "   ")
    with pytest.raises(SystemExit, match="not set: ASSEMBLYAI_API_KEY"):
        server.main()

    monkeypatch.setenv("ASSEMBLYAI_API_KEY", "aai-k")
    with pytest.raises(Started):
        server.main()

    # Also required when assemblyai is only configured as ENGINE_FALLBACK
    monkeypatch.delenv("ASSEMBLYAI_API_KEY", raising=False)
    monkeypatch.setenv("DASHSCOPE_API_KEY", "dk")
    monkeypatch.setattr(asr, "ENGINE", "qwen")
    monkeypatch.setattr(asr, "DRAFT_ENGINE", "qwen")
    monkeypatch.setattr(asr, "ENGINE_FALLBACK", "assemblyai")
    with pytest.raises(SystemExit, match="not set: ASSEMBLYAI_API_KEY"):
        server.main()


def test_engine_segs_squeeze_unsqueeze_maps_utterances_and_words(monkeypatch, fast_aai, store):
    """With SQUEEZE_KEEP_S enabled, utterance and word ms times map back into window time."""
    def handler(req):
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/sq1"})
        if req.method == "POST":
            return httpx2.Response(200, json={
                "id": "tr-sq",
                "status": "completed",
                "text": "Hello world.",
                "utterances": [{
                    "speaker": "A",
                    "start": 1600,
                    "end": 3400,
                    "text": "Hello world.",
                    "words": [
                        {"text": "Hello", "start": 1600, "end": 2200, "speaker": "A"},
                        {"text": "world.", "start": 2300, "end": 3400, "speaker": "A"},
                    ],
                }],
            })
        raise AssertionError("unexpected")

    mock(monkeypatch, handler)
    monkeypatch.setattr(asr, "SQUEEZE_KEEP_S", 3.0)
    # Kept spans: [8500, 13500] and [28500, 33000]
    segs = anyio.run(asr.engine_segs, np.zeros(60 * SR, np.int16), [(10, 12), (30, 31.5)], None, "assemblyai")
    assert len(segs) == 1
    assert (segs[0]["start_ms"], segs[0]["end_ms"], segs[0]["speaker"]) == (10100, 11900, "SPEAKER_A")
    assert [(w["start_ms"], w["end_ms"], w["text"]) for w in segs[0]["words"]] == [
        (10100, 10700, "Hello"),
        (10800, 11900, " world."),
    ]


def test_align_words_mismatch_omits_words_and_preserves_spaces():
    """P1-1: ITN mismatch in utterances omits words so split_speakers cannot corrupt utterance text;
    in _segments_from_words, fallback spacing preserves English spaces and ''.join(words) == text."""
    # Utterances branch with ITN mismatch ($50 vs "50" + "dollars")
    segs = assemblyai_asr.sentences({
        "status": "completed",
        "text": "I paid $50 today.",
        "utterances": [{
            "speaker": "A",
            "start": 0,
            "end": 4000,
            "text": "I paid $50 today.",
            "words": [
                {"text": "I", "start": 0, "end": 400, "speaker": "A"},
                {"text": "paid", "start": 450, "end": 1000, "speaker": "A"},
                {"text": "50", "start": 1050, "end": 1800, "speaker": "A"},
                {"text": "dollars", "start": 1850, "end": 2800, "speaker": "A"},
                {"text": "today.", "start": 2850, "end": 4000, "speaker": "A"},
            ],
        }],
    })
    assert len(segs) == 1
    assert segs[0]["text"] == "I paid $50 today."
    assert "words" not in segs[0]
    # split_speakers with orthogonal embeddings must leave utterance text intact
    vecs = [np.array([1.0, 0.0]), np.array([1.0, 0.0]), np.array([0.0, 1.0]), np.array([0.0, 1.0])]
    split = transcript.split_speakers(segs[0], np.zeros(4 * SR, np.int16), lambda y: vecs.pop(0) if vecs else np.array([0.0, 1.0]))
    assert [p["text"] for p in split] == ["I paid $50 today."]

    # _segments_from_words branch: ITN mismatch & empty payload["text"] keep English spacing + CJK no-space
    en_mismatch = assemblyai_asr.sentences({
        "status": "completed",
        "text": "I paid $50 today.",
        "utterances": None,
        "words": [
            {"text": "I", "start": 0, "end": 200},
            {"text": "paid", "start": 250, "end": 500},
            {"text": "50", "start": 550, "end": 750},
            {"text": "dollars", "start": 800, "end": 1100},
            {"text": "today.", "start": 1150, "end": 1500},
        ],
    })
    assert len(en_mismatch) == 1
    assert en_mismatch[0]["text"] == "I paid 50 dollars today."
    assert "".join(w["text"] for w in en_mismatch[0]["words"]) == en_mismatch[0]["text"]
    assert transcript._word_bounds(en_mismatch[0], 2000) is not None

    empty_text_fallback = assemblyai_asr.sentences({
        "status": "completed",
        "text": "",
        "utterances": None,
        "words": [
            {"text": "Hello", "start": 100, "end": 400},
            {"text": "world.", "start": 450, "end": 900},
        ],
    })
    assert empty_text_fallback[0]["text"] == "Hello world."
    assert "".join(w["text"] for w in empty_text_fallback[0]["words"]) == "Hello world."

    zh_fallback = assemblyai_asr.sentences({
        "status": "completed",
        "text": "",
        "utterances": None,
        "words": [
            {"text": "你好，", "start": 100, "end": 400},
            {"text": "GitHub", "start": 450, "end": 700},
            {"text": "世界。", "start": 750, "end": 1000},
        ],
    })
    assert zh_fallback[0]["text"] == "你好， GitHub 世界。"
    assert "".join(w["text"] for w in zh_fallback[0]["words"]) == zh_fallback[0]["text"]


def test_whitespace_word_tokens_and_edge_cases(monkeypatch, fast_aai):
    """P1-2 & P2s: whitespace-only word tokens do not falsely split sentences; end<start clamped;
    non-numeric Retry-After handled; unknown status redacted; fits() rejects whitespace;
    _request raises original 429/5xx when retry delay exceeds remaining deadline."""
    # Whitespace-only word tokens (leading & middle) do not split sentence or break ''.join == text
    segs = assemblyai_asr.sentences({
        "status": "completed",
        "text": "Hello world.",
        "utterances": None,
        "words": [
            {"text": "   ", "start": 0, "end": 50},
            {"text": "Hello", "start": 100, "end": 400},
            {"text": " ", "start": 410, "end": 430},
            {"text": "world.", "start": 450, "end": 900},
        ],
    })
    assert len(segs) == 1
    assert segs[0]["text"] == "Hello world."
    assert "".join(w["text"] for w in segs[0]["words"]) == "Hello world."

    # Word with end < start is clamped to end_ms == start_ms
    clamped = assemblyai_asr.sentences({
        "status": "completed",
        "text": "Hi",
        "utterances": [{"speaker": "A", "start": 500, "end": 400, "text": "Hi", "words": [{"text": "Hi", "start": 500, "end": 400}]}],
    })
    assert clamped[0]["start_ms"] == 500 and clamped[0]["end_ms"] == 500
    assert clamped[0]["words"] == [{"start_ms": 500, "end_ms": 500, "text": "Hi"}]

    # fits() rejects whitespace-only terms
    assert not assemblyai_asr.fits("   ")
    assert assemblyai_asr.fits("AllDayRec")

    # Non-numeric / HTTP-date Retry-After falls back cleanly to exponential backoff
    outcomes = [
        httpx2.Response(429, headers={"Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"}, text="rate limited"),
        httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/d1"}),
        httpx2.Response(200, json={"id": "tr-d1", "status": "completed", "text": "ok", "utterances": []}),
    ]
    mock(monkeypatch, lambda req: outcomes.pop(0))
    assert anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))[0]["text"] == "ok"

    # Unexpected status redacts API key
    sentinel = "fake-credential-status-776655"
    monkeypatch.setenv("ASSEMBLYAI_API_KEY", sentinel)

    def unknown_handler(req):
        if req.url.path == "/v2/upload":
            return httpx2.Response(200, json={"upload_url": "https://cdn.assemblyai.com/upload/u2"})
        return httpx2.Response(200, json={"id": "tr-u2", "status": f"unknown-{sentinel}"})

    mock(monkeypatch, unknown_handler)
    with pytest.raises(RuntimeError) as exc:
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert "assemblyai unexpected status" in str(exc.value)
    assert "[REDACTED]" in str(exc.value)
    assert sentinel not in str(exc.value)

    # _request raises original 429 HTTPError (not TimeoutError) when retry delay >= remaining deadline
    monkeypatch.setattr(assemblyai_asr, "RETRY_BASE_S", 5.0)
    monkeypatch.setattr(assemblyai_asr, "RETRY_MAX_S", 5.0)
    monkeypatch.setattr(assemblyai_asr, "WAIT_S", 0.5)
    tries = []
    mock(monkeypatch, lambda req: tries.append(1) or httpx2.Response(429, text="slow"))
    with pytest.raises(urllib.error.HTTPError) as http_exc:
        anyio.run(assemblyai_asr.transcribe, _sample_audio(1.0))
    assert http_exc.value.code == 429 and len(tries) == 1
