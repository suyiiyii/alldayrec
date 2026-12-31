"""Shared chat transport. Callers own their prompts, schemas and evidence rules.

    LLM_BASE_URL, LLM_API_KEY, LLM_MODEL   any OpenAI-compatible /chat/completions endpoint
    ASK_LLM_BASE_URL, ASK_LLM_API_KEY, ASK_LLM_MODEL   the questions' (kind ask, ask.py) instead, each unset: LLM_*'s
    ASK_LLM_EXTRA   a JSON object of more request fields for those, e.g. {"thinking": {"type": "disabled"}}
    LLM_FALLBACK_BASE_URL, LLM_FALLBACK_API_KEY, LLM_FALLBACK_MODEL   a backup endpoint, all three set or none (off):
        any call above (every kind) that times out, gets a 429 or a 5xx, or cannot connect is sent there once
"""
import contextvars
import json
import logging
import os
import secrets
import time
import urllib.error
from contextlib import contextmanager

from alldayrec import db, net, tenant

log = logging.getLogger("live")


_admission = contextvars.ContextVar("model_admission", default=None)


@contextmanager
def while_current(check):
    """Validate the input immediately before each outbound attempt, including retries."""
    binding = _admission.set(check)
    try:
        yield
    finally:
        _admission.reset(binding)


class Superseded(Exception):
    """The input changed while waiting for processing to resume."""


def failover(e: Exception) -> bool:
    """Worth the backup provider: a timeout, a 429, a 5xx, no connection; not a 4xx (the request itself is wrong)."""
    if isinstance(e, urllib.error.HTTPError):
        return e.code == 429 or e.code >= 500
    return isinstance(e, (TimeoutError, urllib.error.URLError))


def input_current():
    check = _admission.get()
    return check is None or check()


async def _wait_for_submission():
    check = _admission.get()
    if check is None:
        return await tenant.wait_processing()
    import anyio
    while True:
        if tenant._interactive.get():
            await tenant.require_processing()
            if not check():
                raise Superseded()
            return
        allowed = await tenant.processing_allowed()
        if not check():
            raise Superseded()
        if allowed:
            return
        owner = tenant.current.get(None)
        if owner is not None:
            if not owner.draining:
                with anyio.move_on_after(1):
                    await owner.drain_requested.wait()
            if owner.draining:
                raise tenant.TenantDraining
        else:
            await anyio.sleep(1)


async def call(messages: list[dict], timeout: int = 300, kind: str = "summary", on_delta=None, *, _operation=None, **extra) -> dict:
    """One chat call, extra fields as they are (tools, response_format): the raw response; raises on HTTP errors. Kept
    in the calls table as `kind` (summary, split, hints, profile, recap, resolve, live, ask): time, tokens, the error, never the text;
    a call cut off (the task cancelled) too, as CancelledError. on_delta: streamed (stream: true), each piece of the
    reply's text awaited as on_delta(text) as it comes, the response put together as a whole one (stream_reply).
    A failure worth it (failover) goes once to LLM_FALLBACK_* when set, its row's engine `fallback:<model>`; not once
    a streamed reply has begun (its pieces are out)."""
    await _wait_for_submission()
    env = lambda k: kind == "ask" and os.environ.get("ASK_" + k) or os.environ[k]
    more = json.loads(os.environ.get("ASK_LLM_EXTRA") or "{}") if kind == "ask" else {}  # the ask endpoint's own fields
    operation = _operation or secrets.token_hex(16)
    started = False
    async def piece(text):
        nonlocal started
        started = True
        await on_delta(text)
    try:
        return await _call(env("LLM_BASE_URL"), env("LLM_API_KEY"), env("LLM_MODEL"), "", messages, timeout, kind, on_delta and piece, {**more, **extra}, operation=operation)
    except Exception as e:
        fb = [os.environ.get(f"LLM_FALLBACK_{k}") for k in ("BASE_URL", "API_KEY", "MODEL")]
        if not all(fb) or started or not failover(e):
            raise
        log.warning("llm %s: %s, once more on the fallback provider", kind, type(e).__name__)
        return await _call(*fb, "fallback:", messages, timeout, kind, on_delta, extra, operation=operation)


async def _call(base: str, key: str, model: str, mark: str, messages, timeout, kind, on_delta, extra, *, operation=None) -> dict:
    """One endpoint's chat call (call), its calls row's engine mark + model."""
    req = {"model": model, "messages": messages, **extra}
    if on_delta:
        req |= {"stream": True, "stream_options": {"include_usage": True}}
    t, usage, err = time.perf_counter(), {}, None
    url, body = base.rstrip("/") + "/chat/completions", json.dumps(req).encode()
    headers = {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}
    options = getattr(tenant.current.get(None), "chat_options", None)
    retries = 1
    if options and base.rstrip("/") in options.endpoints:
        retries = max(1, options.attempts)
        reserved = {key.lower() for key in headers}
        headers.update((k, v) for k, v in options.headers if k.lower() not in reserved)
    submitted = []
    received = False

    async def lines():
        nonlocal received
        async for line in net.lines("POST", url, timeout, content=body, headers=headers):
            received = True
            yield line
    try:
        for attempt in range(retries):
            await _wait_for_submission()
            submitted.append(mark + model)
            try:
                if on_delta:
                    out = await stream_reply(lines(), on_delta)
                else:
                    out = json.loads((await net.request("POST", url, timeout, content=body, headers=headers)).content)
                break
            except urllib.error.HTTPError:
                raise  # an HTTP response is not a transport failure
            except urllib.error.URLError:
                if received or attempt + 1 >= retries:
                    raise
                import anyio
                await anyio.sleep(0.3 * (attempt + 1))
        usage = out.get("usage") or {}
        return out
    except BaseException as e:
        err = f"{type(e).__name__}: {e}"[:120]
        raise
    finally:
        db.add_call(kind, mark + model, None, round((time.perf_counter() - t) * 1000), err,
                    prompt_tokens=usage.get("prompt_tokens"), completion_tokens=usage.get("completion_tokens"),
                    operation=operation, attempts=submitted)


async def stream_reply(lines, on_delta) -> dict:
    """An SSE chat stream as one response {choices: [{message: {content, tool_calls}}], usage}: the text's pieces sent
    to on_delta as they come, a tool call's pieces (by index: its id and name first, its arguments in parts) joined,
    a thinking model's reasoning_content too (DeepSeek wants it back with the tool results)."""
    text, think, tools, usage = [], [], {}, {}
    async for line in lines:
        if not line.startswith("data:") or (d := line[5:].strip()) == "[DONE]":
            continue
        m = json.loads(d)
        usage = m.get("usage") or usage
        for c in m.get("choices") or []:
            dl = c.get("delta") or {}
            think.append(dl.get("reasoning_content") or "")
            if dl.get("content"):
                text.append(dl["content"])
                await on_delta(dl["content"])
            for tc in dl.get("tool_calls") or []:
                x = tools.setdefault(tc.get("index", 0), {"id": "", "type": "function", "function": {"name": "", "arguments": ""}})
                x["id"] = tc.get("id") or x["id"]
                f = tc.get("function") or {}
                x["function"]["name"] += f.get("name") or ""
                x["function"]["arguments"] += f.get("arguments") or ""
    msg = {"role": "assistant", "content": "".join(text) or None, **({"reasoning_content": "".join(think)} if any(think) else {})}
    if tools:
        msg["tool_calls"] = [tools[k] for k in sorted(tools)]
    return {"choices": [{"message": msg}], "usage": usage}


async def complete(messages: list[dict], timeout: int = 300, kind: str = "summary", **extra) -> tuple[dict, dict]:
    """One chat call answering a JSON object: (parsed reply, raw response); raises on HTTP errors and on a reply that is not JSON.
    extra: more request fields (reasoning_effort)."""
    raw = await call(messages, timeout, kind, response_format={"type": "json_object"}, **extra)
    return json.loads(raw["choices"][0]["message"]["content"]), raw
