"""Synthetic class scores, real HTTP handler, no network or model files."""
import numpy as np
import pytest
from fastapi.testclient import TestClient

from alldayrec import compute, infer, infer_server, music, sound


@pytest.mark.parametrize("positive", [True, False])
def test_local_and_remote_share_one_pass_and_the_original_threshold(monkeypatch, positive):
    classes = np.zeros((3, 521), np.float32)
    classes[:, music.MUSIC] = [.9, .8, .7] if positive else [.2, .5, .6]
    classes[:, music.SPEECH] = [.5, .6, .4]
    calls = []

    def scores(wav):
        calls.append(len(wav))
        assert wav.dtype == np.float32
        assert np.mean(wav) == pytest.approx(.1)
        return classes

    monkeypatch.setattr(sound, "yamnet_scores", scores)
    monkeypatch.setattr(infer, "embedder", lambda: None)
    local = compute.Local()
    audio = np.full(32000, 100, np.int16)
    margin = float((classes[:, music.MUSIC] - classes[:, music.SPEECH]).mean())
    expected = dict(model=infer.YAMNET, music=float(classes[:, music.MUSIC].mean()),
                    speech=float(classes[:, music.SPEECH].mean()), score=margin, threshold=music.MUSIC_MIN)
    assert compute.music_evidence(local.music, audio) == (positive, expected)
    assert calls == [len(audio)]
    assert local.music(audio) is positive
    assert music.score(audio) == margin
    assert calls == [len(audio)] * 3

    monkeypatch.setitem(infer_server.state, "compute", local)
    monkeypatch.setitem(infer_server.state, "token", "stub")
    remote = object.__new__(compute.Remote)
    client = TestClient(infer_server.app)

    def post(op, samples, parse):
        assert op == "music"
        response = client.post("/music", content=samples.tobytes(), headers={"Authorization": "Bearer stub"})
        assert response.status_code == 200
        assert response.json()["music"] is positive  # a legacy client's entire view of the new response
        return parse(response.json())

    monkeypatch.setattr(remote, "_post", post)
    calls.clear()
    assert compute.music_evidence(remote.music, audio) == (positive, expected)
    assert calls == [len(audio)]
    assert remote.music(audio) is positive
    assert calls == [len(audio)] * 2


@pytest.mark.parametrize("extra", [
    {}, {"scores": None}, {"scores": {"model": "unknown"}},
    {"scores": dict(model=infer.YAMNET, music=.9, speech=.5, threshold=.2, score="invalid")},
    {"scores": dict(model=infer.YAMNET, music=.9, speech=.5, threshold=.2, score=float("nan"))},
    {"scores": dict(model=infer.YAMNET, music=.9, speech=.5, threshold=.2, score=.9)},
    {"scores": dict(model=infer.YAMNET, music=.9, speech=.5, threshold=.5, score=.4)},
])
def test_bool_only_or_invalid_score_metadata_never_invents_scores_or_retries(extra):
    remote = object.__new__(compute.Remote)
    calls = []

    def post(op, samples, parse):
        calls.append(op)
        return parse({"music": True, **extra})

    remote._post = post
    assert compute.music_evidence(remote.music, np.ones(20, np.int16)) == (True, None)
    assert calls == ["music"]


def test_plain_callback_and_overrides_keep_their_own_behavior(monkeypatch):
    calls = []
    audio = np.zeros(10, np.int16)

    class Override(compute.Local):
        def music(self, samples):
            calls.append(len(samples))
            return True

        def music_evidence(self, samples):
            pytest.fail("a custom bool callback cannot inherit a different classifier")

    custom = object.__new__(Override)
    monkeypatch.setattr(compute, "Local", Override)
    assert compute.music_evidence(custom.music, audio) == (True, None)
    monkeypatch.setattr(music, "heard", lambda x: False)
    assert compute.music_evidence(music.heard, audio) == (False, None)
    assert calls == [10]
