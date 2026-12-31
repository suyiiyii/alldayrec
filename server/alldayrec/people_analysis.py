"""People own name suggestions and refreshes of existing profiles, independently of summary production."""
import logging

from alldayrec import model_client
from alldayrec import db, hints, person_profiles, speakers, summary, tenant, ws
from alldayrec.core import conversation_rows
from alldayrec.tenant import T

log = logging.getLogger("live")


async def on_names(c, body, revision):
    if body.get("model") and not db.name_hints(c["id"]):
        rows = conversation_rows(c)
        await name_hints(c, summary.media_labels(rows, summary.not_live(body)))


async def on_profiles(c, body, revision):
    # One serial reader per tenant. A profile reads all available conversations, so it also covers
    # the person's other already-committed summaries. Later changes get a fresh pass.
    seq = c["_analysis_sequence"]
    for name in set(c.get("participants") or ()):
        if name == "我" or speakers.ANON.fullmatch(name) or not db.profile(name):
            continue
        if T().profiles_through.get(name, 0) >= seq:
            continue
        high = db.kv("summary_commit_seq")
        try:
            await person_profiles.make_profile(name, auto=True)
        except tenant.TenantDraining:
            raise
        except Exception as exc:
            log.warning("automatic profile refresh failed: %s", type(exc).__name__)
        else:
            T().profiles_through[name] = high


async def name_hints(c: dict, media: set[str]):
    """What each label was called (hints.py), once per conversation with a summary call (a rename carries them over in
    apply_rename). A failure is logged."""
    if not set(c.get("participants") or []) - {"我", "S?"} - media:
        return
    revision = db.kv(f"conversation_revision:{c['id']}")
    try:
        h = await hints.hints(c, conversation_rows(c), media)
    except tenant.TenantDraining:
        raise
    except Exception as e:
        log.warning("name hints %s failed: %r", c["id"], e)
        return
    await tenant.wait_processing()
    with db.tx() as t:
        if (not model_client.input_current() or db.resolve_conversation(c["id"]) != c["id"]
                or db.kv(f"conversation_revision:{c['id']}") != revision or db.name_hints(c["id"])):
            return
        db.put_name_hints(h, t)
    if h["names"]:
        T().speakers["at"] = 0.0
        ws.note(f"对话 {c['start'][11:19]}：听出 {len(h['names'])} 个称呼，可在对话页确认", "state")
