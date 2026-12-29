---
type: explanation
---

# Limitations and roadmap

## Current limitations

- **In mainland China and the EU you build the iOS app yourself.** The App Store version isn't offered there; an app built with Xcode and installed with a free Apple ID has to be installed again after 7 days.
- **The LLM and the default ASR run in the cloud.** Running fully local needs `ENGINE=local` (worse than Qwen on far-field audio, see [ASR benchmark](./asr-benchmark.md)) plus an LLM server you run yourself.
- **Short conversations get no summary.** A conversation with under 60 seconds of speech doesn't go to the LLM, and its first sentence becomes the title, unless 「立即总结」 (Summarize now) was tapped while it was going on.

## Roadmap

- **Smaller card-shaped open hardware**: our own board with onboard storage, buzzer, and button is in development (the firmware already supports our newer in-house recorder boards); model name, parts list, and build notes will be published after first-article testing.
- **Import from the command line**: import recording files you already have with one command.
- **Timeline desktop split view**: the People page already uses a wide-screen split view; next is bringing split list + detail to the Timeline page.
- **Player & BLE polish**: keep improving the conversation player, follow-along highlight, and recorder BLE sync efficiency.


The roadmap changes; the latest discussion is in [GitHub issues](https://github.com/suyiiyii/alldayrec/issues).
