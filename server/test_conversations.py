"""Anonymous speech contributes time, not a guessed identity."""
from alldayrec.conversations import split

T = "2026-10-05T10:00:"


def test_unnamed_first_sentence_opens_the_conversation():
    rows = [dict(start=T + "00.000", end=T + "05.000", speaker="S?", text="喂，在吗"),
            dict(start=T + "10.000", end=T + "30.000", speaker="我", text="在的，你说")]
    [c] = split(rows)
    assert [r["speaker"] for r in c["sentences"]] == ["S?", "我"] and c["start"] == T + "00.000", c
    assert c["participants"] == ["我"] and c["speech_s"] == 25, c


def test_only_unnamed_speech_is_still_searchable():
    for text in ("嗯", "会议改在下周五"):
        [c] = split([dict(start=T + "00.000", end=T + "30.000", speaker="S?", music=1, text=text)])
        assert c["speech_s"] == 30 and c["participants"] == []
        assert c["sentences"][0]["text"] == text


def test_non_speech_markers_never_create_a_conversation():
    for text in ("[音乐]", "♪", "(Music)", "", "【静音】"):
        assert split([dict(start=T + "00.000", end=T + "30.000", speaker="S?", music=1, text=text)]) == []
