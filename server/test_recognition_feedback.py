"""A synthetic recipient receives only approved copies. Self-hosted reports keep their local behavior."""
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from alldayrec import auth, db, routes_sentences, tenant

URL = "/api/recognition-feedback"
BODY = {"grant": "once", "note": "Wrong term", "consent": True}


class Inbox:
    def __init__(self):
        self.sent = []

    def preview(self, subject, session):
        assert (subject, session) == ("user", "s1")
        return "once", 7

    def submit(self, subject, session, grant, note, sentence):
        self.sent.append((subject, session, grant, note, sentence))


@pytest.fixture
def app(tmp_path):
    api = FastAPI()
    api.include_router(routes_sentences.router)
    owner = tenant.Tenant("user", "", tmp_path, tmp_path / "audio")
    tenant.call(owner, db.init)
    api.state.auth = auth.AuthResult(owner, subject="user", token_kind="session", extras={"session_id": "s1"})
    api.state.recognition_feedback = Inbox()

    @api.middleware("http")
    async def authenticate(request, call_next):
        request.scope["auth"] = api.state.auth
        handle = tenant.current.set(owner)
        try:
            return await call_next(request)
        finally:
            tenant.current.reset(handle)

    with TestClient(api) as client:
        yield client, api.state
    tenant.call(owner, db.close_thread)


def test_preview_and_explicit_authorization(app):
    client, state = app
    policy = client.get(URL)
    assert policy.headers["cache-control"] == "no-store"
    assert policy.json() == {"mode": "text", "purpose": "recognition_review_v1", "retention_days": 7, "grant": "once"}
    assert not state.recognition_feedback.sent
    for changes in ({"consent": False}, {"consent": 1}, {"note": " "}, {"sentence": ""}, {"sentence": "a" * 4001},
                    {"audio": "no"}, {"row": {}}, {"device": "x"}, {"speaker": "S2"}, {"start": "12:10"}, {"id": "f1"}):
        assert client.post(URL, json={**BODY, **changes}).status_code == 400
    assert client.post(URL, json={"note": "No permission", "grant": "once"}).status_code == 400
    assert client.post("/api/sentences/f1/report", json={"note": "x"}).status_code == 409
    assert not state.recognition_feedback.sent
    assert client.post(URL, json=BODY).json() == {"accepted": True}
    assert client.post(URL, json={**BODY, "sentence": "one line"}).json() == {"accepted": True}
    assert state.recognition_feedback.sent == [
        ("user", "s1", "once", "Wrong term", None), ("user", "s1", "once", "Wrong term", "one line"),
    ]
    assert client.get("/api/reports").json() == []


def test_report_denied_or_unavailable(app):
    client, state = app
    original = state.auth
    for principal in (None, auth.AuthResult(original.tenant), auth.AuthResult(
            original.tenant, scopes=frozenset({"read"}), subject="user", token_kind="session", extras={"session_id": "s1"})):
        state.auth = principal
        assert client.get(URL).status_code == client.post(URL, json=BODY).status_code == 403
    state.auth = original

    def failed(*args):
        raise RuntimeError("sensitive storage error")

    state.recognition_feedback.preview = state.recognition_feedback.submit = failed
    for result in (client.get(URL), client.post(URL, json=BODY)):
        assert result.status_code == 503 and "sensitive" not in result.text
    assert not client.get("/api/reports").json()


def test_local_report_stays_local(app):
    client, state = app
    del state.recognition_feedback
    assert client.get(URL).json() == {"mode": "local"}
    assert client.post(URL, json=BODY).status_code == 404
    local = {"page": "live", "row": {"start": "2026-01-02T08:00:00.000", "text": "A draft"}, "note": "Check this"}
    assert client.post("/api/sentences/f1/report", json=local).json()["id"] > 0
    assert client.get("/api/reports").json()[0]["note"] == local["note"]
