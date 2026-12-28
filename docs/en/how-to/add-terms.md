---
type: how-to
description: "Keep the names, companies, products and jargon you use under Me → Terms: speech recognition listens for them, and summaries and answers fix words that sound like them."
---

# How to add terms

Transcripts often turn rare names, product names and jargon into words that sound alike. Put those words in the term list: speech recognition listens for them, and summaries and **Ask AI** spell a word that sounds like one of them the way the list does.

## Add, change and remove terms

1. Open **Me → Terms** (`/terms`) in the web app.
2. Type a term in the box and press Enter, or tap **Add**.
3. To change a term, tap it, edit it in the box, and press Enter or tap **Save**. Press Esc to cancel.
4. To remove a term, tap the **×** next to it.

A term is at most 30 characters, on one line. A change takes effect at once: the next audio sent for recognition and the next summary use it.

People you named on the People page (the names in the voiceprint bank, except 我) are added by themselves and shown under **Names added for you**. You do not need to add them.

## How each engine uses the list

When there are more terms than an engine takes, the most recently used come first: a term you typed counts from when you added or changed it, and a name from the last conversation the person was in.

| Engine | Sent as | Limit |
|---|---|---|
| `qwen` (final), `qwen-stream` (drafts) | Bailian's inline hotwords, `vocabulary`, each at weight 4 | 2000 terms; a term with Chinese characters up to 15 characters, an English one up to 7 words; longer ones are left out |
| `volc` | Volcengine's inline hotwords, `corpus.context` | 5000 terms; each up to 9 characters; longer ones are left out |
| `stepfun-sse`, `stepfun` | StepFun's `hotwords` | 500 terms |
| `assemblyai` | AssemblyAI's `keyterms_prompt` | 200 terms; each up to 50 characters and up to 6 words |
| `stepfun-file`, `local` | Not sent | — |

With `stepfun`, speakers and sentence breaks come from the file-mode recognition service, which gets no terms. The text comes from the SSE call, which does.

When an engine refuses a request with the terms (a 4xx, or a failed task that says a parameter is bad), the window is sent again at once without them, so transcripts do not stop. That engine then gets no terms for an hour, the log has a warning, and the metric `lr_hotwords_rejected_total{engine}` goes up by 1. To turn the terms off for every engine, set `HOTWORDS=0` ([configuration](../reference/configuration.md)).

With every engine, the prompts for summaries, the live analysis (while a conversation goes on and when it ends) and **Ask AI** carry the list (up to 200 terms).

## Read the list from an AI agent

An AI agent connected over MCP can read the list with the `terms` tool (read-only). See [MCP tools](../reference/mcp.md).

## Local search terms

Set `LOCAL_TERMS_TENANTS=alice,bob` and restart to enable this only for the listed tenants. Empty disables it. AllDayRec and TestFlight are presets. To add presets, set e.g. `LOCAL_TERMS_SEEDS='{"alice":["ExampleKit","MyApp"]}'`. The first 50 entries per tenant are considered. Use 2 to 30 Chinese characters, English letters or digits and start with a non-digit.

In the latest 30,000 sentences, a built-in term such as USB, WiFi or macOS joins the list when it appears on at least three different dates outside music. Opening the list or searching for a relevant word refreshes the counts, cached for ten minutes. Tap a term to search the timeline. Whole-term queries also find variations in case, spaces and hyphens such as USB and U-S-B. Extra matches respect ASCII letter and digit boundaries. Existing substring matches stay.

**Disable** stops expansion for a term. **Enable** restores it. This affects web timeline search only. It does not edit transcripts or add these words to speech or summary requests. To use one as a manual term, choose **Copy to field**, check it and press **Add**.
