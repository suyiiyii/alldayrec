"""HTTP caching (ETag, 304 Not Modified, Cache-Control) and account-scope cookies for web pages and assets."""
import os
from pathlib import Path

from fastapi.testclient import TestClient

from alldayrec import auth, core, db, routes_pages, server, tenant


def _setup(tmp_path: Path, monkeypatch, tokens=("tok-alice", "tok-bob")):
    dist = tmp_path / "dist"
    assets = dist / "assets"
    assets.mkdir(parents=True)
    (dist / "index.html").write_text('<!doctype html><script src="/assets/app-aaa111.js"></script>\n', encoding="utf-8")
    (assets / "app-aaa111.js").write_text("console.log('v1');\n", encoding="utf-8")
    monkeypatch.setattr(routes_pages, "DIST", dist)

    tenants = []
    for i, tok in enumerate(tokens):
        d = tmp_path / f"t{i}"
        d.mkdir()
        t = tenant.Tenant(f"tenant-{i}", tok, d, d / "rec")
        tenant.call(t, db.init)
        tenants.append(t)
    monkeypatch.setattr(core, "TENANTS", tenants)
    return dist, tenants


def test_index_html_etag_304_and_deploy_invalidation(tmp_path, monkeypatch):
    dist, _ = _setup(tmp_path, monkeypatch)
    c = TestClient(server.app)
    hdrs = {"Authorization": "Bearer tok-alice"}

    # Initial fetch: 200 with Cache-Control: no-cache, ETag, and Last-Modified
    r1 = c.get("/", headers=hdrs)
    assert r1.status_code == 200
    assert r1.headers["cache-control"] == "no-cache"
    etag1 = r1.headers["etag"]
    lm1 = r1.headers["last-modified"]
    assert etag1.startswith('"') and etag1.endswith('"')
    assert "app-aaa111.js" in r1.text

    # Revalidate with exact strong ETag -> 304 empty body
    r2 = c.get("/", headers={**hdrs, "If-None-Match": etag1})
    assert r2.status_code == 304
    assert r2.content == b""
    assert r2.headers["etag"] == etag1
    assert r2.headers["cache-control"] == "no-cache"

    # Revalidate with reverse-proxy weak ETag (e.g. Caddy encode gzip -> W/"...") -> 304
    r3 = c.get("/live", headers={**hdrs, "If-None-Match": f"W/{etag1}"})
    assert r3.status_code == 304
    assert r3.content == b""

    # Revalidate with If-Modified-Since (no If-None-Match) -> 304
    r4 = c.get("/speakers", headers={**hdrs, "If-Modified-Since": lm1})
    assert r4.status_code == 304

    # Simulate frontend deploy: index.html changes to new hashed bundle with the exact same byte length and mtime!
    old_st = (dist / "index.html").stat()
    (dist / "index.html").write_text('<!doctype html><script src="/assets/app-bbb222.js"></script>\n', encoding="utf-8")
    os.utime(dist / "index.html", ns=(old_st.st_atime_ns, old_st.st_mtime_ns))

    r5 = c.get("/", headers={**hdrs, "If-None-Match": etag1})
    assert r5.status_code == 200
    assert "app-bbb222.js" in r5.text
    assert r5.headers["etag"] != etag1
    assert r5.headers["cache-control"] == "no-cache"

    # Mismatched If-None-Match must NOT fall through to If-Modified-Since (RFC 9110 §13.1.3)
    r6 = c.get("/", headers={**hdrs, "If-None-Match": '"stale"', "If-Modified-Since": r5.headers["last-modified"]})
    assert r6.status_code == 200


def test_assets_immutable_and_304(tmp_path, monkeypatch):
    _setup(tmp_path, monkeypatch)
    c = TestClient(server.app)
    hdrs = {"Authorization": "Bearer tok-alice"}

    r1 = c.get("/assets/app-aaa111.js", headers=hdrs)
    assert r1.status_code == 200
    assert r1.headers["cache-control"] == "public, max-age=31536000, immutable"
    etag = r1.headers["etag"]

    r2 = c.get("/assets/app-aaa111.js", headers={**hdrs, "If-None-Match": etag})
    assert r2.status_code == 304
    assert r2.headers["cache-control"] == "public, max-age=31536000, immutable"
    assert r2.content == b""

    r3 = c.get("/assets/missing.js", headers=hdrs)
    assert r3.status_code == 404


def test_token_redirect_no_store_and_scope_cookie_isolation(tmp_path, monkeypatch):
    _, tenants = _setup(tmp_path, monkeypatch)
    c = TestClient(server.app)

    # ?token= sets HttpOnly token + non-HttpOnly lr_scope and no-store on the 303 redirect
    r_redir = c.get("/?token=tok-alice", follow_redirects=False)
    assert r_redir.status_code == 303
    assert r_redir.headers["location"] == "/"
    assert r_redir.headers["cache-control"] == "no-store"
    set_cookies = r_redir.headers.get_list("set-cookie")
    token_cookie = next(x for x in set_cookies if x.startswith("token="))
    scope_cookie = next(x for x in set_cookies if x.startswith(f"{auth.SCOPE_COOKIE}="))
    assert "httponly" in token_cookie.lower()
    assert "httponly" not in scope_cookie.lower()
    alice_scope = auth.scope_id(tenants[0])
    bob_scope = auth.scope_id(tenants[1])
    assert alice_scope != bob_scope
    assert "tok-alice" not in alice_scope and "tenant-0" not in alice_scope
    assert f"{auth.SCOPE_COOKIE}={alice_scope}" in scope_cookie

    # Switching account on same server updates lr_scope immediately
    r_switch = c.get("/?token=tok-bob", follow_redirects=False)
    assert r_switch.status_code == 303
    bob_cookie = next(x for x in r_switch.headers.get_list("set-cookie") if x.startswith(f"{auth.SCOPE_COOKIE}="))
    assert f"{auth.SCOPE_COOKIE}={bob_scope}" in bob_cookie

    # Public immutable /assets/* must never receive per-tenant Set-Cookie headers even when lr_scope is absent
    c_asset = TestClient(server.app)
    c_asset.cookies.set("token", "tok-alice")
    r_asset = c_asset.get("/assets/app-aaa111.js")
    assert r_asset.status_code == 200
    assert r_asset.headers["cache-control"] == "public, max-age=31536000, immutable"
    assert r_asset.headers.get_list("set-cookie") == []

    # Existing cookie session without lr_scope gets lr_scope backfilled automatically on page responses
    c_legacy = TestClient(server.app)
    c_legacy.cookies.set("token", "tok-alice")
    r_page = c_legacy.get("/")
    assert r_page.status_code == 200
    assert any(x.startswith(f"{auth.SCOPE_COOKIE}={alice_scope}") for x in r_page.headers.get_list("set-cookie"))

    # Once lr_scope matches, subsequent 304 responses don't re-send Set-Cookie
    r_304 = c_legacy.get("/", headers={"If-None-Match": r_page.headers["etag"]})
    assert r_304.status_code == 304
    assert r_304.headers.get_list("set-cookie") == []

    # Bearer-only API requests don't get Set-Cookie
    r_bearer = TestClient(server.app).get("/api/status", headers={"Authorization": "Bearer tok-alice"})
    assert r_bearer.status_code == 200
    assert r_bearer.headers.get_list("set-cookie") == []
