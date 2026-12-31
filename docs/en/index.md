---
layout: home
# Keep the SEO title aligned with the README hook; the hero uses the brand tagline.
title: "An open-source, self-hosted recorder for your whole day, so your agent knows you"
titleTemplate: "AllDayRec — :title"
hero:
  name: AllDayRec（全天录）
  text: "Record your whole day, so your agent knows you"
  tagline: 'Record every day with the devices you already have: wear an open-source recorder, use your phone, or import audio from other devices. It becomes a personal memory on your own server—with playable original audio for every sentence and an MCP endpoint your AI agent can query.<br>Pronounced "all day rec".'
  image:
    src: https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-en-20261229.png
    alt: "The Live page: real-time captions with an AI topic summary keeping up (sample data)"
  actions:
    # the online demo is pages of its own next to the docs: target keeps the docs' router from taking the link
    - theme: brand
      text: Try the demo
      link: /demo/
      target: _self
    - theme: alt
      text: Start here
      link: /en/start
    - theme: alt
      text: Quickstart
      link: /en/tutorial/first-run
    - theme: alt
      text: Architecture
      link: /en/explanation/architecture
    - theme: alt
      text: GitHub
      link: https://github.com/suyiiyii/alldayrec
features:
  - title: Multi-source capture & open hardware
    details: iPhone (App Store), Android (Google Play / APK), browser recording, and audio file import; live sync with open-source BLE recorders (LR-X1 / LR-P3) and Anker Soundcore Work.
    link: /en/how-to/install-app
  - title: Dual-layer ASR & local voiceprints
    details: In-process FireRed VAD and ReDimNet2 voiceprints (pure-NumPy clustering; optional standalone <code>--infer</code> node). Cloud finalization supports Qwen, Doubao, StepFun, and AssemblyAI Universal-2, or local <code>ENGINE=local</code>.
    link: /en/how-to/change-asr-engine
  - title: L1 + S1 + L2 layered memory
    details: Strictly linear L1 segments underneath; opt-in S1 Curator extracts embedded phone calls and L2 <code>Episode</code> folds interrupted same-session segments with unified summaries, deduplicated to-dos, and lossless unmerge.
    link: /en/explanation/architecture
  - title: Speaker recognition & persona_v2
    details: Recognizes your voice and named people with audio evidence review and one-click voiceprint wipe (<code>DELETE /api/voiceprints</code>); opt-in <code>persona_v2</code> builds profiles strictly from each speaker's own verified sentences.
    link: /en/explanation/privacy
  - title: Todo Gate, FTS5 & MCP
    details: Opt-in 5-dimension Todo Gate filters casual remarks (with one-tap restore), and <code>todo_auto</code> auto-closes items when later speech confirms completion or cancellation; SQLite FTS5 bigram full-text search; remote MCP for web/cloud AI (revocable read-only links) and local agents.
    link: /en/how-to/connect-mcp
  - title: Audio ownership & multi-tenant
    details: Hourly storage on local disk or S3, four audio retention choices and isolated tenants.
    link: /en/reference/configuration
---

<div class="vp-doc" style="max-width: 960px; margin: 40px auto 0; padding: 0 24px">

## Get the app

<div class="home-badges">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-en-20261229.svg" alt="Download on the App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-en-20261229.svg" alt="Get it on Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-en-20261229.svg" alt="Download Android APK from GitHub Releases"></a>
</div>

## Interface preview

<div class="home-gallery">
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-en-20261229.png" alt="Timeline showing an L2 Episode folded card and Daily Recap">
    <figcaption>Timeline with L2 Episode &amp; Daily Recap</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-en-20261229.png" alt="L2 Episode detail with unified summary, interruption divider, and deduplicated todos">
    <figcaption>L2 Episode detail &amp; lossless unmerge</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-en-20261229.png" alt="persona_v2 person profile with sentence-grounded evidence links">
    <figcaption>persona_v2 sentence-grounded profile</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-en-20261229.png" alt="FTS5 bigram full-text search with ranked results">
    <figcaption>FTS5 ranked full-text search</figcaption>
  </figure>
</div>

## Docs

- [Start here](./start.md): let an AI agent install it or follow the steps for your OS, add an API key, scan the QR code with your phone and record your first conversation (Mac / Windows graphical launcher coming soon).
- [Tutorials](./tutorial/first-run.md): start from scratch, run the server, and see your first transcribed sentence in the web UI.
- [How-to guides](./how-to/run-uvx.md): deploy with uvx, Docker, or source; install and pair the phone app; bind a recorder; import audio; switch ASR engines; connect MCP; add tenants; back up and upgrade.
- [Reference](./reference/configuration.md): configuration, HTTP API, MCP tools, the `lr.py` CLI, web pages and app settings, data layout, model files, hardware, and app privacy policy.
- [Explanation](./explanation/intro.md): what AllDayRec is, architecture and data flow, domain model, privacy, ASR benchmarks, and limitations & roadmap.

For AI agents: <a href="../llms.txt" target="_self">llms.txt</a> (an index of all pages), <a href="../llms-full.txt" target="_self">llms-full.txt</a> (all the content in one file), <a href="../SKILL.md" target="_self">SKILL.md</a> (an agent skill file to deploy and connect AllDayRec). To get any page's Markdown source, replace `.html` in its address with `.md`.

</div>
