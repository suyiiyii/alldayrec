---
layout: home
# Keep the SEO title aligned with the README hook; the hero uses the brand tagline.
title: "An open-source, self-hosted recorder for your whole day, so your agent knows you"
titleTemplate: "AllDayRec — :title"
hero:
  name: AllDayRec（全天录）
  text: "Record your whole day, so your agent knows you"
  tagline: 'AllDayRec listens from morning to night and gives you a day you can search: who said what, what was decided, what you promised. Recordings and text stay on a server you run.<br>Pronounced "all day rec".'
  image:
    src: https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/live-en-20261229.png
    alt: "The Live page: captions as people talk, with a running summary (sample data)"
  actions:
    # the online demo is pages of its own next to the docs: target keeps the docs' router from taking the link
    - theme: brand
      text: Try the demo
      link: /demo/
      target: _self
    - theme: alt
      text: Get started
      link: /en/start
    - theme: alt
      text: GitHub
      link: https://github.com/suyiiyii/alldayrec
features:
  - title: See who said what
    details: On the Live page, captions appear seconds after the words. They become a transcript with names on it. Name a voice once and it is recognized next time.
  - title: Keep track of promises
    details: Each conversation gets a title, a summary, decisions and to-dos. A to-do keeps the sentence it came from, so you can check it.
  - title: Find any sentence
    details: Search titles, summaries and full transcripts. While the audio is kept, tap a line to hear the moment it was said.
  - title: Read a recap each day
    details: A few minutes to see what you talked about yesterday, with whom, and what is still open.
  - title: Ask your agent
    details: Connect Claude Code, Codex or Cursor and ask “What did I promise people last Tuesday?”
    link: /en/how-to/connect-mcp
    linkText: How to connect
  - title: Keep your own data
    details: Keep original audio for good, or clear it after 90, 30 or 0 days. Delete every voiceprint in one step.
    link: /en/explanation/privacy
    linkText: Where your data goes
---

<div class="vp-doc" style="max-width: 960px; margin: 40px auto 0; padding: 0 24px">

## What it looks like {#interface-preview}

<div class="home-gallery">
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/timeline-feed-en-20261229.png" alt="Timeline: a summary of each conversation, yesterday's recap and to-dos">
    <figcaption>Timeline and yesterday's recap</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/episode-en-20261229.png" alt="One conversation: summary, people and topics">
    <figcaption>A conversation, summarized by topic</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/person-en-20261229.png" alt="A person page: introduction and recent news, each with the time it came from">
    <figcaption>A person page, with sources</figcaption>
  </figure>
  <figure>
    <img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/search-en-20261229.png" alt="Searching for “firmware”: matching conversations with the sentences highlighted">
    <figcaption>Search every sentence</figcaption>
  </figure>
</div>

The people and conversations in these screenshots are samples. So is the data in the <a href="../demo/" target="_self">online demo</a>, which needs no installation.

## What you can record with

- **Your phone**: iPhone and Android keep recording with the screen locked.
- **A recorder**: [build one](./reference/hardware.md) from open-source plans and firmware, or connect an [Anker Soundcore Work](./how-to/bind-recorder.md#anker-soundcore-work).
- **A browser**: open the record page and use your computer's microphone.
- **Recordings you already have**: [import audio files](./how-to/import-recordings.md). Each lands on the day it was recorded.

## What you need

- **A computer or server to keep the recordings**: Mac, Windows or Linux. While it is off, your phone keeps recording and uploads later.
- **A phone**: to record and to read your days. A computer's browser is enough for a first try.
- **An API key for speech recognition and a language model**: one Alibaba Cloud Bailian key covers both by default. The software is free. You pay the provider you choose, about ¥0.05 per hour of audio for the default speech engine, plus the language model. You can also [transcribe on your own machine](./how-to/change-asr-engine.md).

Outside services receive the audio or text they work on. Tell the people around you before you record, and follow local law.

## How to start

1. **Start the server on your computer**: follow [Start here](./start.md), or [ask an AI agent on that computer](./start.md#agent) to install it.
2. **Install the phone app**: pick one below. The App Store version is not available in mainland China or the EU. See [the install guide](./how-to/install-app.md).
3. **Connect your phone and say something**: [compare six digits or scan a QR code](./start.md#phone), start recording, and the conversation appears in your timeline once it is transcribed.

<div class="home-badges" id="get-the-app">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-en-20261229.svg" alt="Download on the App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-en-20261229.svg" alt="Get it on Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-en-20261229.svg" alt="Download Android APK from GitHub Releases"></a>
</div>

## Technical details {#docs}

- **Transcription**: speech detection and voiceprints run on your server. Text comes from [the engine you choose](./how-to/change-asr-engine.md): Qwen, Doubao, StepFun, AssemblyAI or a local model.
- **Organizing**: optionally join the parts of one interrupted conversation, and split them again at any time. See [Architecture and data flow](./explanation/architecture.md) and the [domain model](./explanation/domain-model.md).
- **Access**: [MCP](./reference/mcp.md), an [HTTP API](./reference/api.md) and a [command line](./reference/cli.md).
- **Deployment**: run it with [uvx](./how-to/run-uvx.md), [Docker](./how-to/deploy-docker.md) or [from source](./how-to/deploy-without-docker.md), keep audio on a local disk or S3, and serve [several people](./how-to/add-person.md) separately from one server. See [Configuration](./reference/configuration.md).
- **Open source**: MIT licensed. [Contributions](./how-to/contribute.md) are welcome.

For AI agents: <a href="../llms.txt" target="_self">llms.txt</a> (an index of all pages), <a href="../llms-full.txt" target="_self">llms-full.txt</a> (all the content in one file), <a href="../SKILL.md" target="_self">SKILL.md</a> (an agent skill file to deploy and connect AllDayRec). To get any page's Markdown source, replace `.html` in its address with `.md`.

## Contact

For questions and ideas, open a [GitHub issue](https://github.com/suyiiyii/alldayrec/issues). For anything private, write to [suyiiyii@gmail.com](mailto:suyiiyii@gmail.com). See also the [app privacy policy](./reference/app-privacy.md).

</div>
