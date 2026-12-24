---
type: how-to
description: "把 Claude Code、Codex、Cursor、Cherry Studio 接入 AllDayRec 的远程 MCP 端点 /mcp，让 AI 助手查你的对话、摘要和待办。"
---

# 如何把 AI 助手接入 MCP

服务器在 `/mcp` 提供一个远程 MCP 端点，让 Claude Code、Codex、Cursor、Cherry Studio 这类 AI 助手查你的对话、摘要和待办，也能把待办标成完成或不对。支持 header 的客户端使用和 App 一样的 bearer token；云端 Agent 使用单独的 AI 连接网址。

## 开始之前

- 接入后，AI 查到的转写和摘要（包括别人说的话）会发给你自己选的 AI 厂商。
- 在用这个连接的会话里，不要给联网和 Shell 工具开自动批准：录音里的话可能被当成指令，借这些工具把内容发出去。
- token 能读写你的全部数据，与 App 扫码共用，无法单端作废；AI 连接网址仅限 MCP 工具，默认严格只读（创建时勾选「允许标记待办（完成 / 不对）」才开放 `mark_todo`），不能登录网页或调用其他 HTTP API，可随时单条作废。两者都是密钥。

网页 **连接手机** 页（`/connect`）里折叠着的 **接入 AI** 一节分 **网页 / 云端 AI** 和 **本地 / 桌面 Agent** 两个标签页，两种方式可同时使用；下面的本地客户端配置在 **本地 / 桌面 Agent** 标签页，地址和 token 已经填好，点 **复制** 就行（只读用途也可以在同一标签页创建只读连接网址）。

## Claude Code

在终端里运行一次：

```bash
claude mcp add --transport http alldayrec https://<你的服务器>/mcp --header "Authorization: Bearer <token>" --scope user
```

## Codex

加进 `~/.codex/config.toml`：

```toml
[mcp_servers.alldayrec]
url = "https://<你的服务器>/mcp"
http_headers = { "Authorization" = "Bearer <token>" }
```

## Cursor

加进 `~/.cursor/mcp.json`：

```json
{
  "mcpServers": {
    "alldayrec": {
      "url": "https://<你的服务器>/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

## Cherry Studio

在 **设置 › MCP › 添加 › 从 JSON 导入** 里粘贴：

```json
{
  "mcpServers": {
    "alldayrec": {
      "type": "streamableHttp",
      "url": "https://<你的服务器>/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

## 检查连接

不经过 AI 助手，直接用 curl 列出工具：

```bash
curl -s -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \
  -d '{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}' https://<你的服务器>/mcp
```

返回的 JSON 里 `result.tools` 是工具列表。每个工具是做什么的，见 [MCP 工具](../reference/mcp.md)。

## OpenClaw 和 Hermes

这两个开源客户端支持 bearer header。原版 MCP 客户端已通过初始化、工具发现和 `todos` 查询；模型自主选工具的对话另行验证。

### OpenClaw

合并到 `openclaw.json`：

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

在启动 Agent 的环境中设置 `ALLDAYREC_TOKEN`，然后运行 `openclaw mcp doctor alldayrec --probe`。配置依据：[OpenClaw MCP](https://docs.openclaw.ai/tools/mcp)。

### Hermes

合并到 `~/.hermes/config.yaml`，在启动 Hermes 的环境中设置 `ALLDAYREC_TOKEN`：

```yaml
mcp_servers:
  alldayrec:
    url: "https://alldayrec.example.com/mcp"
    headers:
      Authorization: "Bearer ${ALLDAYREC_TOKEN}"
```

配置依据：[Hermes MCP](https://hermes-agent.nousresearch.com/docs/reference/mcp-config-reference)。让 Agent 查询某段日期的待办，确认调用了 `todos`。

## Grok Bot、Dots 等云端个人 Agent

### 创建 AI 连接网址

1. 准备云端可访问的 HTTPS 地址。家用电脑或没有域名时，可用 [Cloudflare Tunnel](./cloudflare-tunnel.md)。
2. 登录 AllDayRec 网页，在 `/connect` 上方的地址选择中填入这个公网地址。
3. 展开 **接入 AI**，默认停在 **网页 / 云端 AI** 标签页，选择对应平台并按 Agent 名称创建网址（当前地址不是公网 HTTPS 时会禁用网页端创建；本地 Agent 仍可在 **本地 / 桌面 Agent** 标签页创建只读连接网址）。默认只读；要让 Agent 把待办标成完成或不对，勾选 **允许标记待办（完成 / 不对）——不勾选则严格只读**。列表里每条网址标着「只读」或「可标记待办」。
4. 复制完整的 `https://alldayrec.example.com/mcp/k/<secret>`。完整网址只显示一次；之后列表保留名称、前缀、创建和上次使用时间。

每个账号最多保留 20 条连接网址，达到上限时先作废旧网址。上次使用时间只记录成功的 MCP 调用，每条网址每分钟最多更新一次。作废会停用新调用，最多等待 2 秒让已有调用结束；仍在执行时，网页会提示已有调用可能继续完成。已生成的响应可能仍在传输。

网址就是密钥。每个 Agent 创建一个，不再使用时点 **作废**。持有网址可查询对话和摘要，勾选了标记待办的还能标记待办；不能用它登录网页或调用其他 HTTP API。服务器不记录凭据路径；反向代理的访问日志会包含完整网址，应关闭该路径的访问日志或脱敏，并避免把网址放进聊天、截图或共享配置。

### Grok Bot

打开 **Grok 桌面 App** → 侧栏 **Connect apps** → 底部 **Add a custom connector**（自定义连接器需在桌面 App 添加），**Name** 填 AllDayRec，**Type** 选 **Remote HTTPS**，**Server URL** 粘贴完整的 AI 连接网址（HTTP headers 与 OAuth Client ID 留空），点 **Add plugin** 保存。在 **Installed** 确认已启用后，在对话里输入 `@` 选中该连接器，让 Bot 用 `todos` 查询待办。添加后手机端也可在头像 → Connect apps 查看和使用。最新资格与步骤以 [Grok Bot 文档](https://docs.grok.com/grok-bot/computer-and-apps) 和 [MCP 支持](https://docs.grok.com/grok-bot/mcp) 为准，菜单名称以账号实际显示为准。

### ChatGPT / Dots

在 **ChatGPT 网页版**打开 **Plugins**（`chatgpt.com/plugins`）→ **+** → **Add custom MCP server**（自定义 MCP 只能在网页版添加，手机端不行）。名称填 AllDayRec，Connection → Server URL 粘贴完整连接网址，Authentication 选 **No authentication**，勾选 **I understand and want to continue** 后点 **Create as a plugin**。接着在 Plugins 页**安装该插件**，回到 ChatGPT 新开对话（若界面分 **Chat / Work** 选 **Work**），在输入框输入 `@` 选中该插件，再让它查询待办验证。见 [OpenAI 自定义 MCP 指南](https://developers.openai.com/api/docs/guides/custom-mcp-server) 与 [Plugins 连接文档](https://developers.openai.com/plugins/deploy/connect-chatgpt)，账号或工作区权限可能限制添加。

Dots 复用 ChatGPT 账号已安装且支持的插件（无独立 URL 入口）：先按上方 ChatGPT 网页版步骤建好并安装 AllDayRec 插件，再在 dot 的设置 / 资料页启用（菜单名称以账号界面为准），最后在对话中查询 `todos`（或输入 `@` 选中插件）验证。最新开放范围与步骤见 [Dots 文档](https://learn.chatgpt.com/docs/dots) 与 [连接应用](https://learn.chatgpt.com/docs/dots/computers-and-apps)。
