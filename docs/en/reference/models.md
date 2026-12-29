---
type: reference
---

# Model files

By default, the server runs four models (one more each with `mn10_as` in `SOUND_MODEL` and with `QUALITY=1`) on the local CPU (onnxruntime, no GPU needed). Their files live in `MODELS_DIR` (by default `DATA_DIR/models`, `data/models` in Docker).

| File | Model | Use | License | Downloaded from |
|---|---|---|---|---|
| `fireredvad-stream-vad.onnx`, `fireredvad-cmvn.ark` | [FireRedVAD](https://github.com/FireRedTeam/FireRedVAD) | Speech detection | Apache-2.0 | FireRedVAD's upstream repository |
| `redimnet2-b6.onnx` | [ReDimNet2](https://github.com/PalabraAI/redimnet2) B6 | Voiceprints | MIT (training data below) | This repository's [`models-v1`](https://github.com/suyiiyii/alldayrec/releases/tag/models-v1) release |
| `pyannote-segmentation-3.0.onnx` | [pyannote segmentation-3.0](https://huggingface.co/pyannote/segmentation-3.0) (sherpa-onnx's ONNX export) | Finding where speakers change inside a sentence (`SPLIT_TURNS`) | MIT | This repository's `models-v1` release |
| `diar_frontend.onnx`, `diar_step.onnx`, `diar_config.json` | [Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) | Optional word-level speaker assignment (only with `DIAR_ENGINE=nemotron`, about 399 MB) | OpenMDW-1.1 (NVIDIA) | [DimQ1 FP32 ONNX](https://huggingface.co/DimQ1/nemotron-3-diarization-onnx/tree/abdef3b34628e38018558aeb701478c9a67458f8) |
| `yamnet.onnx` | [YAMNet](https://github.com/tensorflow/models/tree/master/research/audioset/yamnet) | Music annotation (`MUSIC_DETECT`) and environmental sound (`yamnet` in `SOUND_MODEL`) share the model, with separate windows and levels | Apache-2.0 | This repository's `models-v1` release |
| `mn10_as.onnx` | [EfficientAT](https://github.com/fschmid56/EfficientAT) mn10_as | Environmental sound (downloaded only with `mn10_as` in [`SOUND_MODEL`](./configuration.md#optional-environmental-sound)) | MIT | This repository's `models-v1` release |
| `dnsmos-p808.onnx` | [DNSMOS](https://github.com/microsoft/DNS-Challenge/tree/master/DNSMOS) P.808 (`DNSMOS/model_v8.onnx` as it is, upstream commit `785ab12`) | Daily sound quality (downloaded only with [`QUALITY=1`](./configuration.md#optional-daily-sound-quality)) | CC BY 4.0 (Microsoft) | This repository's `models-v1` release |

With `ENGINE=local` there is one more: sherpa-onnx's X-ASR zh-en model (`x-asr-zipformer-transducer-zh-en-punct-int8-2026-06-03/`). At its first use, the server downloads the model tarball, about 136 MB, from the k2-fsa/sherpa-onnx GitHub Release (or `LOCAL_ASR_URL`) and unpacks it into the same directory.

## Download and verification

- At startup the server downloads the missing files, about 76 MB at the first start (about 96 MB with `mn10_as.onnx`, `dnsmos-p808.onnx` 0.2 MB).
- The sha256 of each file is pinned in [`server/alldayrec/nemotron.py`](https://github.com/suyiiyii/alldayrec/blob/main/server/alldayrec/nemotron.py), [`server/alldayrec/infer.py`](https://github.com/suyiiyii/alldayrec/blob/main/server/alldayrec/infer.py) and [`server/alldayrec/local_asr.py`](https://github.com/suyiiyii/alldayrec/blob/main/server/alldayrec/local_asr.py), and the server accepts only matching files. When a file doesn't match or is missing, the server refuses to start.
- A file that is already there is never downloaded again.
- `server/alldayrec/export_onnx.py` is how maintainers make new release files from the upstream weights. ReDimNet2's export differs byte for byte between machines, so the server refuses a file you export yourself. `mn10_as.onnx` is exported from EfficientAT's `mn10_as_mAP_471.pt` with the 16→32 kHz resampling, the mel spectrogram and the sigmoid inside the graph: 16 kHz waveform in (any length), 527 class scores out.

## The voiceprint model's training data

ReDimNet2's code and weights are MIT, but its training data includes VoxBlink2 (CC BY-NC-SA 4.0). See [THIRD_PARTY_NOTICES.md](https://github.com/suyiiyii/alldayrec/blob/main/THIRD_PARTY_NOTICES.md) and decide for yourself whether that fits your use.

The LLM isn't here: the project doesn't bundle or run an LLM, and uses the external service that `LLM_BASE_URL` points at.
