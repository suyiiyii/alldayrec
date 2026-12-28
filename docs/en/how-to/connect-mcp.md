---
type: how-to
description: "Connect Claude Code, Codex, Cursor or Cherry Studio to AllDayRec's remote MCP endpoint /mcp to search your conversations, summaries and to-dos."
---

# How to connect an AI agent over MCP

The server offers a remote MCP endpoint at `/mcp`. AI agents such as Claude Code, Codex, Cursor and Cherry Studio use it to search your conversations, summaries and to-dos, and to mark a to-do as done or wrong. Clients that accept headers use the app’s bearer token; cloud agents use a separate AI connection link.

## Before you start

- Once connected, the transcripts and summaries the AI finds (including what other people said) go to the AI vendor you picked.
- In sessions that use this connection, don't auto-approve web or shell tools: words in a recording can be taken as instructions and use those tools to send content out.
- The tenant token reads and writes all your data, is shared with app QR sign-in, and cannot be revoked per client. An AI connection link is MCP-only and strictly read-only by default (ticking **Allow marking to-dos (done / wrong)** at creation additionally grants `mark_todo`); it cannot log in to the web UI or call other HTTP APIs, and can be revoked individually. Treat both as keys.

The folded **Connect AI** section of **Connect a phone** (`/connect`) splits into **Web / Cloud AI** and **Local / Desktop Agent** tabs, which can be used at the same time. The local client configs below live under **Local / Desktop Agent** with the address and token filled in—click **Copy** (or create a read-only connection link in the same tab for read-only use).

## Claude Code

Run this once in a terminal:

```bash
claude mcp add --transport http alldayrec https://<your-server>/mcp --header "Authorization: Bearer <token>" --scope user
```

## Codex

Add this to `~/.codex/config.toml`:

```toml
[mcp_servers.alldayrec]
url = "https://<your-server>/mcp"
http_headers = { "Authorization" = "Bearer <token>" }
```

## Cursor

Add this to `~/.cursor/mcp.json`:

```json
{
  "mcpServers": {
    "alldayrec": {
      "url": "https://<your-server>/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

## Cherry Studio

Paste this in **Settings › MCP › Add › Import from JSON**:

```json
{
  "mcpServers": {
    "alldayrec": {
      "type": "streamableHttp",
      "url": "https://<your-server>/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

## Check the connection

List the tools with curl, without an AI agent:

```bash
curl -s -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \
  -d '{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}' https://<your-server>/mcp
```

In the JSON that comes back, `result.tools` is the list of tools. What each tool does is in [MCP tools](../reference/mcp.md).

## OpenClaw and Hermes

Both open-source clients accept bearer headers. Their native MCP clients passed initialization, tool discovery and a `todos` query; model-driven tool selection requires a separate check.

### OpenClaw

Merge into `openclaw.json`:

```json
{
  "mcp": {
    "servers": {
      "alldayrec": {
        "url": "https://alldayrec.example.com/mcp",
        "transport": "streamable-http",
        "headers": { "Authorization": "Bearer ${ALLDAYREC_TOKEN}" }
      }
    }
  }
}
```

Set `ALLDAYREC_TOKEN` in the agent's environment, then run `openclaw mcp doctor alldayrec --probe`. Configuration: [OpenClaw MCP](https://docs.openclaw.ai/tools/mcp).

### Hermes

Merge into `~/.hermes/config.yaml` and set `ALLDAYREC_TOKEN` in Hermes's environment:

```yaml
mcp_servers:
  alldayrec:
    url: "https://alldayrec.example.com/mcp"
    headers:
      Authorization: "Bearer ${ALLDAYREC_TOKEN}"
```

Configuration: [Hermes MCP](https://hermes-agent.nousresearch.com/docs/reference/mcp-config-reference). Ask the agent for todos in a date range and check that it calls `todos`.

## Cloud personal agents: Grok Bot and Dots

### Create an AI connection link

1. Obtain a public HTTPS address. For a home machine or a setup without a domain, use [Cloudflare Tunnel](./cloudflare-tunnel.md).
2. Sign in to AllDayRec and select that public address at the top of `/connect`.
3. Open **Connect AI** (defaults to the **Web / Cloud AI** tab), pick your platform, and create a link named after your agent (creation in the web tab is disabled until a public HTTPS address is selected above; local agents can still create a read-only link under **Local / Desktop Agent**). Links are read-only by default; tick **Allow marking to-dos (done / wrong) — leave unchecked for read-only** to let it mark to-dos. The list marks each link "Read only" or "Can mark to-dos".
4. Copy the full `https://alldayrec.example.com/mcp/k/<secret>` link. It appears once; the list then keeps its name, prefix, creation time and last use.

Each account can keep up to 20 links; revoke an old one before adding another at the limit. Last use records successful MCP calls, at most once per minute per link. Revocation blocks new calls and waits up to 2 seconds for existing calls to finish. If calls remain active, the web page says they may still finish. An already-computed response may still be in transit.

The link is a key. Create one per agent and revoke it when finished. It grants the read tools, plus `mark_todo` when **Allow marking to-dos (done / wrong)** was ticked at creation (links are read-only by default; the list shows which), and cannot log in to the web UI or use other HTTP APIs. The server does not log credential paths; reverse-proxy access logs contain the full URL. Disable or redact logs for this path, and keep the link out of chats, screenshots and shared configs.

### Grok Bot

Open the **Grok desktop app** → sidebar **Connect apps** → **Add a custom connector** at the bottom (custom connectors must be added on desktop). Set **Name** to AllDayRec, **Type** to **Remote HTTPS**, paste the full connection link into **Server URL** (leave HTTP headers and OAuth empty), and click **Add plugin**. Confirm it appears under **Installed**, then in chat type `@` to select the connector and ask it for `todos`. Once added, it is also available on mobile via avatar → Connect apps. See [Grok Bot apps](https://docs.grok.com/grok-bot/computer-and-apps) and [MCP support](https://docs.grok.com/grok-bot/mcp) for current eligibility and steps; menu labels can vary by account.

### ChatGPT / Dots

On **ChatGPT web**, open **Plugins** (`chatgpt.com/plugins`) → **+** → **Add custom MCP server** (custom MCP servers can only be added on the web, not mobile). Enter AllDayRec, paste the full link under Connection → Server URL, choose **No authentication**, check **I understand and want to continue**, and click **Create as a plugin**. Then **install the plugin** on the Plugins page, start a new chat (choose **Work** if Chat / Work is shown), type `@` to select the plugin, and ask for `todos` to verify. See the [custom MCP guide](https://developers.openai.com/api/docs/guides/custom-mcp-server) and [Connect ChatGPT](https://developers.openai.com/plugins/deploy/connect-chatgpt); account or workspace policies may apply.

Dots reuse supported plugins installed on your ChatGPT account (there is no separate URL form): first add and install AllDayRec via ChatGPT web above, enable it in your dot's settings / profile (exact menu labels follow your account UI), then query `todos` (or select it with `@`) in chat to verify. See [Meet dots](https://learn.chatgpt.com/docs/dots) and [Computers and apps](https://learn.chatgpt.com/docs/dots/computers-and-apps) for current availability and setup.
