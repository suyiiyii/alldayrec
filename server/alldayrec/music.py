"""The optional music annotation of a sentence. It can coexist with a speaker identity.
Model: YAMNet (AudioSet's 521 classes, infer.YAMNET) over the sentence brought to -20 dBFS; its score is the mean over
YAMNet's 0.96 s frames of P(Music) - P(Speech), and MUSIC_MIN or more is music. The level matters: a song from a
speaker across the room reaches the recorder at about -61 dBFS (the people talking near it: -43), and as it came
YAMNet heard silence in it (2 % of the sung sentences scored 0.3).

Measured 10-24 on the test instance, on sentences as the final layer cuts them (at most 15 s): 0 of 1752 sentences of
10 conversations without media scored 0.2 (the highest 0.03); 72 % of 492 sentences in the songs of 6 conversations
did (the rest mostly faint lyrics, -60 to -74 dBFS, half of them under 1.5 s), 1.2 % of the owner's 329 sentences said
while those songs played, 5 % of 276 sentences of videos. Synthetic (3 TTS voices, 6 instrumentals, 2 songs): songs
and instrumentals alone 100 %, speech alone 0 %, speech over music 43 % with the speech 6 dB louder, 80 % at the same
level, 88 % with the music 3 dB louder. CPU: ~8 ms per second of audio on one core of a 16-core desktop, 3 % of what
the sentence's voiceprint takes.

MUSIC_DETECT=0 turns off this annotation without changing voice extraction.
"""
import os

import numpy as np


ON = os.environ.get("MUSIC_DETECT", "1") != "0"
MUSIC_MIN = 0.2
SPEECH, MUSIC = 0, 132  # YAMNet's class indices (yamnet_class_map.csv)


def evidence(x: np.ndarray) -> tuple[bool, dict]:
    """One annotation window, retaining both class means even below the threshold."""
    from alldayrec.infer import YAMNET
    from alldayrec.sound import yamnet_scores
    rms = np.sqrt(np.mean(np.square(x, dtype=np.float64))) / 32768
    p = yamnet_scores((x * (0.1 / max(rms, 1e-4) / 32768)).astype(np.float32))  # -20 dBFS, at most +60 dB
    # Keep the original operation order at the threshold, including float32 rounding.
    margin = float(np.mean(p[:, MUSIC] - p[:, SPEECH]))
    return margin >= MUSIC_MIN, {"model": YAMNET, "music": float(np.mean(p[:, MUSIC])),
                                 "speech": float(np.mean(p[:, SPEECH])), "score": margin, "threshold": MUSIC_MIN}


def score(x: np.ndarray) -> float:
    """int16 16 kHz samples -> mean P(Music) - P(Speech) over YAMNet's frames, -1 to 1."""
    return evidence(x)[1]["score"]


def heard(x: np.ndarray) -> bool:
    return score(x) >= MUSIC_MIN
