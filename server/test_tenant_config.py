"""Invalid tenant configuration fails at startup without exposing configuration values."""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from alldayrec import tenant


SECRET = "synthetic-secret-never-log"
ONE = {"id": "sample", "token": SECRET, "data": "data", "recordings": "recordings"}


@pytest.mark.parametrize("content", [
    b"\xff",
    '[{"token": "' + SECRET + '",',
    json.dumps({"tenants": [ONE]}),
    *[json.dumps(x) for x in (None, True, 12, SECRET)],
    *[json.dumps([x]) for x in (None, True, 12, SECRET, [])],
    *[json.dumps([{k: v for k, v in ONE.items() if k != missing}]) for missing in ONE],
    *[json.dumps([{**ONE, field: value}]) for field in ONE for value in (None, True, 12, [], {})],
    *[json.dumps([{**ONE, "lang": value}]) for value in (True, 12, [], {}, "fr", SECRET)],
    json.dumps([{**ONE, "id": SECRET, "lang": "fr"}]),
    *[json.dumps([{**ONE, key: value}]) for key in ("memory_capture", "seg_emb", "persona_v2", "place", "place_async", "place_sensitive", "voice_tools", "media_view", "client_perf", "curator", "episodes") for value in (None, 1, "true", [], SECRET)],
    *[json.dumps([{**ONE, "todo_gate": value}]) for value in (None, True, 1, "auto", [], SECRET)],
])
def test_invalid_config_exits_cleanly(tmp_path, content):
    check_invalid_config(tmp_path, content)


def check_invalid_config(tmp_path, content, setup=""):
    path = tmp_path / "tenants.json"
    original = content if isinstance(content, bytes) else content.encode()
    path.write_bytes(original)
    path.chmod(0o600)
    result = subprocess.run(
        [sys.executable, "-c", "from pathlib import Path; from alldayrec.tenant import load; "
         "import json, sys\n" + setup + "\nload(Path(sys.argv[1]))", str(path)],
        capture_output=True, text=True, timeout=10,
        env={**os.environ, "PYTHONPATH": str(Path(tenant.__file__).parent.parent)},
    )
    output = result.stdout + result.stderr
    assert result.returncode != 0
    assert str(path) in result.stderr
    assert "expected a JSON array of objects" in result.stderr
    assert all(field in result.stderr for field in ONE)
    assert "Traceback" not in output and SECRET not in output
    if setup:
        assert result.stderr == (f"{path}: JSON exceeds parser limits; expected a JSON array of objects "
                                 "with string fields id, token, data, recordings, optional lang (zh or en), memory_capture, sound, seg_emb, persona_v2, place, place_async, place_sensitive, voice_tools, media_view, client_perf, curator, episodes (true or false) and todo_gate (off, shadow or on)\n")
    assert result.stdout == ""
    assert path.read_bytes() == original and path.stat().st_mode & 0o777 == 0o600


@pytest.mark.parametrize("content, limit, error", [
    ('[' * 1100 + '"' + SECRET + '"' + ']' * 1100,
     "sys.setrecursionlimit(300)", "RecursionError"),
    ('[{"token":"' + SECRET + '","id":' + '1' * 5000 + '}]',
     "sys.set_int_max_str_digits(640)", "ValueError"),
], ids=["nesting-limit", "integer-digit-limit"])
def test_json_parser_limits_exit_cleanly(tmp_path, content, limit, error):
    # Limits vary by Python version/settings. Set them only in the child, and
    # prove the real decoder hits the intended limit before exercising load().
    setup = f"""
{limit}
try:
    json.loads(Path(sys.argv[1]).read_text())
except {error}:
    pass
else:
    raise AssertionError("JSON parser limit was not reached")
"""
    check_invalid_config(tmp_path, content, setup)


@pytest.mark.parametrize("error", [ValueError, RecursionError])
def test_tenant_construction_errors_propagate(tmp_path, monkeypatch, error):
    path = tmp_path / "tenants.json"
    path.write_text(json.dumps([ONE]))
    path.chmod(0o600)

    def broken_tenant(*args, **kwargs):
        raise error("construction error")

    monkeypatch.setattr(tenant, "Tenant", broken_tenant)
    with pytest.raises(error, match="construction error"):
        tenant.load(path)


@pytest.mark.parametrize("lang", [None, "", "zh", "en"])
def test_valid_config_keeps_language_fallback(tmp_path, monkeypatch, lang):
    monkeypatch.setenv("UI_LANG", "en")
    path = tmp_path / "tenants.json"
    path.write_text(json.dumps([{**ONE, "lang": lang, "extra": "ignored"}]))
    path.chmod(0o600)
    loaded, = tenant.load(path)
    assert (loaded.id, loaded.token, loaded.data, loaded.recordings, loaded.lang) == (
        ONE["id"], SECRET, Path("data"), Path("recordings"), lang or "en")


@pytest.mark.parametrize("key", ["memory_capture", "seg_emb", "persona_v2", "place", "place_async", "place_sensitive", "voice_tools", "media_view", "client_perf", "curator", "episodes"])
@pytest.mark.parametrize("given, want", [(None, False), (False, False), (True, True)])
def test_flags_are_off_unless_asked(tmp_path, key, given, want):
    path = tmp_path / "tenants.json"
    path.write_text(json.dumps([{**ONE, **({} if given is None else {key: given})}]))
    path.chmod(0o600)
    loaded, = tenant.load(path)
    assert getattr(loaded, key) is want


@pytest.mark.parametrize("given, want", [(None, "off"), ("off", "off"), ("shadow", "shadow"), ("on", "on")])
def test_todo_gate_defaults_off_and_accepts_modes(tmp_path, given, want):
    path = tmp_path / "tenants.json"
    path.write_text(json.dumps([{**ONE, **({} if given is None else {"todo_gate": given})}]))
    path.chmod(0o600)
    loaded, = tenant.load(path)
    assert loaded.todo_gate == want


def test_deploy_checks_standalone_tenant_before_dependency_sync(tmp_path):
    """The existing virtualenv can load the new configuration without the new signal package."""
    config = tmp_path / "tenants.json"
    config.write_text(json.dumps([dict(ONE, place=True, place_async=True)]))
    config.chmod(0o600)
    program = ('import sys\nsys.modules["blinker"] = None\n' + Path(tenant.__file__).read_text()
               + '\nassert load()[0].place_async\n')
    result = subprocess.run([sys.executable, "-"], cwd=tmp_path, input=program, capture_output=True,
                            env={**os.environ, "DATA_DIR": str(tmp_path)}, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
