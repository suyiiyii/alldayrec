"""Tenant-local permission transitions, partial expiry and retry with synthetic vectors and no providers."""
import datetime as dt
import json
from pathlib import Path

import anyio
import numpy as np
import pytest
from fastapi import HTTPException

from alldayrec import bank, core, db, late, late_merge, mcp_server, people, routes_voices, tenant, voice_learning, voice_tools
from alldayrec import voiceprints as vp
from alldayrec.diarist import Diarist


A, B = np.eye(2, dtype=np.float32)
NOW = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
DAY = dt.timedelta(days=1)


class Policy(vp.AllowAllVoiceprintPolicy):
    def __init__(self):
        self.scope = "full"
        self.ttl = None
        self.fail_reset = False

    def evaluate(self, tenant_id, headers=None, *, client_ip=None):
        if self.scope == "unavailable":
            raise TypeError("configuration unavailable")
        return vp.VoiceprintPolicyDecision(allowed=self.scope != "off", allow_other=self.scope == "full",
                                          segment_max_age_days=self.ttl)

    def on_voiceprints_cleared(self, tenant_id):
        if self.fail_reset:
            raise OSError("offline")
        self.scope = "off"


@pytest.fixture
def grant(tmp_path):
    t = tenant.Tenant("fixture", "", tmp_path, tmp_path / "rec", voice_tools=True)
    handle = tenant.current.set(t)
    policy = Policy()
    old = vp.set_policy_provider(policy)
    try:
        db.init()
        yield policy
    finally:
        db.close_thread()
        tenant.current.reset(handle)
        vp.set_policy_provider(old)


def seed():
    with db.tx() as t:
        vp.upsert_vote(t, role="owner", name="我", embedding=A, source_conv_id="c1")
        vp.upsert_vote(t, role="other", name="Blair", embedding=B, source_conv_id="c1")
        t.execute("INSERT INTO people VALUES ('Blair',1,?)", (db.blob(B),))
        db.insert_voices(t, [dict(conv="c1", label="Blair", e=B, clip="sample.ogg")])
        bank.save_owner({"owner": A})


def sample(c, start, i):
    ms = round(start.timestamp()*1000)
    at = core.iso(start.astimezone().replace(tzinfo=None))
    row = dict(id=f"r{i}", start=at, end=at, source="mic", speaker="S1", text="text remains")
    ids = db.insert_sentences(c, [row])
    return db.put_seg_embs(c, "mic", [row], ids, [("mic", ms, ms+1000, 0, "S1", "fixture",
                                                    np.asarray(B, np.float16).tobytes(), 0., 0, 0)])


def test_owner_only_then_revoked_no_cached_names_or_writes(grant):
    seed()
    stamp = vp.matching_stamp()
    who = tenant.T()
    owner, others = vp.matching_banks()
    assert owner and "Blair" in others
    dia = Diarist(owner, people=others)
    who.dias.append(dia)
    who.speakers.update(groups=[{"name": "Blair"}], vec={"voice": B})
    db.put_kv("voicecheck", {"card": {"name": "Blair"}})
    grant.scope = "self"
    vp.invalidate_matching()
    assert not dia.people and not who.speakers["vec"] and not db.kv("voicecheck")["card"]
    assert vp.matching_banks()[0] and not vp.matching_banks()[1]
    assert [r["role"] for r in vp.list_vault()] == ["owner"]
    assert not db.voices() and not db.people() and not voice_tools.on() and not people.speaker_groups()
    assert not vp.vault_pool_mean("Blair") and not voice_learning.voice_of("c1", "Blair")
    with db.tx() as c:
        assert not vp.upsert_vote(c, role="other", name="Blair", embedding=A)
        assert not vp.record_ignored(c, embedding=B)
        assert not bank.learn(c, "Blair", "c1", [])
        who.seg_emb = True
        assert not sample(c, NOW, 1)
    rows = [{"speaker": "我"}, {"speaker": "Blair"}, {"speaker": "S1"}]
    vp.filter_labels(rows)
    assert [r["speaker"] for r in rows] == ["我", "S2", "S1"]
    for mode in ("off", "unavailable"):
        grant.scope = mode
        rows = [{"speaker": "我"}, {"speaker": "Blair"}]
        vp.filter_labels(rows, stamp)
        assert [r["speaker"] for r in rows] == ["S1", "S2"]
        assert not vp.list_vault() and not bank.owner_bank() and vp.matching_banks() == ({}, {})
        assert not vp.policy_allows_embed()
        assert not anyio.run(late.conversation_vectors, {})
    # Revoking permission does not erase the original text or historical votes.
    assert db.contact("Blair") and db.conn().execute("SELECT count(*) FROM voiceprint_vault").fetchone()[0] == 2


def test_partial_expiry_cannot_revive_a_ledger_row(grant):
    with db.tx() as c:
        for cid, vector, expires in (("old", A, NOW - DAY), ("fresh", B, NOW + DAY)):
            vp.upsert_vote(c, role="other", name="Casey", embedding=vector, source_conv_id=cid,
                           expires_at=expires.isoformat(), now=NOW - DAY*3)
            c.execute("INSERT INTO enrolled VALUES ('Casey',?,NULL,1,?)", (cid, db.blob(vector)))
        bank.recompute(c, "Casey")
    assert np.allclose(db.people()["Casey"][1], [B])
    before = vp.clear_generation()
    assert vp.purge_expired(now=NOW)["purged"] == 1
    assert vp.clear_generation() > before
    assert [r[0] for r in db.conn().execute("SELECT conv FROM enrolled")] == ["fresh"]
    assert np.allclose(db.people()["Casey"][1], [B])
    db.init()
    assert np.allclose(db.people()["Casey"][1], [B])


def test_expired_vote_not_mixed_on_same_source(grant):
    with db.tx() as c:
        vid = vp.upsert_vote(c, role="other", name="Casey", embedding=A, source_conv_id="old",
                             expires_at=(NOW - DAY).isoformat(), now=NOW - 2*DAY)
        assert vp.touch_matched([vid], now=NOW, inactivity_days=20) == 0
        vp.upsert_vote(c, role="other", name="Casey", embedding=B, source_conv_id="old", now=NOW)
    assert np.allclose(vp.list_vault()[0]["embedding"], B)


def test_expired_owner_rebuild_retries_after_restart(grant, monkeypatch):
    with db.tx() as c:
        vp.upsert_vote(c, role="owner", name="我", embedding=A, source_conv_id="old",
                       expires_at=(NOW - DAY).isoformat(), now=NOW - 2*DAY)
        vp.upsert_vote(c, role="owner", name="我", embedding=B, source_conv_id="new")
    bank.save_owner({"old": A, "fresh": B})
    sidecar = core.owner_npz().with_name(core.owner_npz().name + ".prev")
    sidecar.write_bytes(b"old")
    with monkeypatch.context() as mp:
        def fail(_):
            raise PermissionError("busy")
        mp.setattr(bank, "save_owner", fail)
        with pytest.raises(PermissionError):
            vp.purge_expired(now=NOW)
    db.close_thread()
    assert db.kv("voiceprints_owner_rebuild")
    assert np.allclose(list(bank.owner_bank().values()), [B])
    assert vp.purge_expired(now=NOW)["owner_recomputed"]
    assert not sidecar.exists() and not db.kv("voiceprints_owner_rebuild")
    assert np.allclose(list(bank.owner_bank().values()), [B])


def test_storage_opt_in_and_acquisition_age(grant):
    with db.tx() as c:
        assert not sample(c, NOW, 1)
        tenant.T().seg_emb = True
        assert sample(c, NOW - 5*DAY, 2)
        assert sample(c, NOW - DAY, 3)
        db.insert_voices(c, [dict(conv=f"c{i}", label="S1", e=A, clip_start=at) for i, at in
                             enumerate([core.iso((NOW - 4*DAY).astimezone().replace(tzinfo=None)),
                                        core.iso((NOW - DAY).astimezone().replace(tzinfo=None)), None])])
    assert not vp.purge_expired(now=NOW)["purged_segments"]
    grant.ttl = 2
    assert {r["conv"] for r in db.voices()} == {"c1"}
    assert not voice_learning.voice_of("c0", "S1")
    assert voice_learning.voice_of("c1", "S1")
    result = vp.purge_expired(now=NOW, inactivity_days=3, hard_cap_days=2)
    assert (result["purged_segments"], result["purged_voices"]) == (1, 1)
    assert db.conn().execute("SELECT count(*) FROM voices WHERE e IS NOT NULL").fetchone()[0] == 2
    with db.tx() as c:
        sample(c, NOW - 4*DAY, 4)
    assert db.conn().execute("SELECT count(*) FROM seg_emb").fetchone()[0] == 1
    assert db.conn().execute("SELECT count(*) FROM sentences").fetchone()[0] == 4


def test_failed_clear_retries_both_files_and_policy(grant, monkeypatch):
    seed()
    d = tenant.T().data / "voices" / "clips"
    d.mkdir(parents=True)
    clip = d / "sample.ogg"
    clip.write_bytes(b"fixture")
    grant.fail_reset = True
    unlink = Path.unlink
    def fail(path, *args, **kwargs):
        if path in (clip, core.owner_npz()):
            raise PermissionError("busy")
        return unlink(path, *args, **kwargs)
    with monkeypatch.context() as mp:
        mp.setattr(Path, "unlink", fail)
        with pytest.raises(HTTPException) as exc:
            anyio.run(routes_voices.voiceprints_clear)
        assert exc.value.status_code == 503
    db.close_thread()
    assert vp.cleanup_pending() and not bank.owner_bank() and not vp.policy_allows_embed()
    assert not db.voices() and db.contact("Blair")
    grant.fail_reset = False
    result = vp.clear_voiceprints(retry_only=True)
    assert result["cleared"] and not clip.exists() and not core.owner_npz().exists()
    assert not vp.cleanup_pending() and grant.scope == "off"


def test_mcp_in_flight_revocation_discards_tool_response(grant, monkeypatch):
    def pending(*args):
        grant.scope = "off"
        return "not for display", False, {"private": "not for display"}
    monkeypatch.setattr(mcp_server, "call", pending)
    status, payload = mcp_server.handle(dict(jsonrpc="2.0", id=1, method="tools/call", params=dict(name="voiceprint")), {})
    assert status == 200 and payload["result"]["isError"]
    assert "not for display" not in str(payload)


def test_mean_expires_with_earliest_input_even_with_a_fresh_preview(grant):
    old = core.iso((NOW - 3*DAY).astimezone().replace(tzinfo=None))
    recent = core.iso((NOW - DAY).astimezone().replace(tzinfo=None))
    with db.tx() as c:
        db.insert_voices(c, [dict(conv="mixed", label="S1", e=A + B, clip_start=recent),
                             dict(conv="fresh", label="S1", e=B, clip_start=recent)])
        c.execute("UPDATE voices SET used=? WHERE conv='mixed'",
                  (json.dumps([[recent, recent, "mic"], [old, old, "mic"]]),))
    assert len(db.voices()) == 2
    grant.ttl = 2
    assert [r["conv"] for r in db.voices()] == ["fresh"]
    assert voice_learning.voice_of("mixed", "S1") is None
    assert not voice_tools.labels("mixed", {})
    assert vp.purge_expired(now=NOW, inactivity_days=2)["purged_voices"] == 1
    assert db.conn().execute("SELECT e FROM voices WHERE conv='mixed'").fetchone()[0] is None
    assert np.allclose(voice_learning.voice_of("fresh", "S1")[0], B)


@pytest.mark.parametrize("complete", [True, False])
def test_merged_voice_keeps_first_input_even_without_full_gate_provenance(grant, complete):
    old = core.iso((NOW - 3*DAY).astimezone().replace(tzinfo=None))
    recent = core.iso((NOW - DAY).astimezone().replace(tzinfo=None))
    first, second = [recent, recent, "mic"], [old, old, "mic"]
    target = dict(conv="mixed", label="S1", clip_start=recent)
    with db.tx() as t:
        late_merge.put_voice(t, dict(target, e=db.blob(A), used=json.dumps([first])))
        assert json.loads(t.execute("SELECT used FROM voices").fetchone()[0]) == [first]
        late_merge.put_voice(t, dict(target, e=db.blob(B), first_sample_ms=db.ms(old),
                                     used=[second, first] if complete else None))
        db.insert_voices(t, [dict(target, conv="fresh", e=A)])
    row = db.conn().execute("SELECT * FROM voices WHERE conv='mixed'").fetchone()
    assert row["first_sample_ms"] == db.ms(old) and row["clip_start"] == recent
    assert (json.loads(row["used"]) if row["used"] else None) == ([first, second] if complete else None)
    assert np.allclose(voice_learning.voice_of("mixed", "S1")[0], late_merge.unit(A+B))
    grant.ttl = 2
    assert [r["conv"] for r in db.voices()] == ["fresh"]
    assert not voice_learning.voice_of("mixed", "S1") and not voice_tools.labels("mixed", {})
    assert vp.purge_expired(now=NOW, inactivity_days=2)["purged_voices"] == 1
    assert db.conn().execute("SELECT first_sample_ms FROM voices WHERE conv='mixed'").fetchone()[0] is None
    assert np.allclose(voice_learning.voice_of("fresh", "S1")[0], A)
