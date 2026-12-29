"""People services are callable without mounting a router, including stale edit failures."""
import ast
from pathlib import Path

import anyio
import pytest
from fastapi import HTTPException

from alldayrec import audio_window, people, person_profiles, routes_audio, routes_speakers


def test_route_import_boundaries():
    # Include lazy imports in error/retraction paths, not just the import-time graph.
    root = Path(people.__file__).parent
    services = {"people", "person_identity", "person_profiles", "voice_learning", "audio_window"}
    for name in services | {"summaries", "speaker_eval", "voiceprints", "voice_tools", "routes_voices", "routes_sentences", "routes_speakers", "routes_people"}:
        for node in ast.walk(ast.parse((root / f"{name}.py").read_text(encoding="utf-8"))):
            if isinstance(node, (ast.Import, ast.ImportFrom)):
                targets = [alias.name for alias in node.names]
                if isinstance(node, ast.ImportFrom) and node.module:
                    targets.append(node.module)
                for target in targets:
                    assert not any(part.startswith("routes_") for part in target.split(".")), (name, target)
                    if name in services:
                        assert target.split(".")[0] != "fastapi", (name, target)


def test_edit_and_profile_error_translation(tmp_path):
    from alldayrec import db

    db.open_db(tmp_path / "empty.db")
    with pytest.raises(people.UnknownConversation):
        people.apply_rename("missing", "S1", "Alice")
    with pytest.raises(HTTPException) as error:
        anyio.run(routes_speakers.rename, "missing", {"from": "S1", "to": "Alice"})
    assert (error.value.status_code, error.value.detail) == (404, "no such conversation")
    with pytest.raises(person_profiles.NoConversations):
        anyio.run(person_profiles.make_profile, "Alice")
    with pytest.raises(HTTPException) as error:
        anyio.run(routes_speakers.person_profile, "Alice")
    assert (error.value.status_code, error.value.detail) == (404, "no conversation with this name")
    with pytest.raises(people.UndoUnavailable):
        people.undo_changes("stale")
    with pytest.raises(HTTPException) as error:
        anyio.run(routes_speakers.speaker_undo, {"undo": "stale"})
    assert error.value.status_code == 409


def test_unavailable_audio_has_separate_http_translation():
    # A zero-length interval never reaches the decoder or requires an audio store.
    t = "2026-01-01T00:00:00"
    with pytest.raises(audio_window.NoRecording):
        anyio.run(audio_window.cut, t, t, "pcm")
    with pytest.raises(HTTPException) as error:
        anyio.run(routes_audio.cut, t, t, "pcm")
    assert (error.value.status_code, error.value.detail) == (404, "no recording covers this time")
