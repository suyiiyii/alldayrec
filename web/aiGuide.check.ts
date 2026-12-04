// node --experimental-strip-types web/aiGuide.check.ts: the 引导语 carries the address, the MCP endpoint and the token
// as given (the page passes a mask to show it, the real token to copy it), in the page's language; a URL-only AI is
// sent to the page's 「AI 连接网址」 by its name there, and 到期 is due or overdue, as mcp_server.py's due() is.
import assert from "node:assert/strict";
import { aiGuide } from "./src/lib/aiGuide.ts";
import en from "./src/locales/en.json" with { type: "json" };
import zh from "./src/locales/zh.json" with { type: "json" };

const addr = "https://rec.example.com",
  tok = "tok-123";
for (const lang of ["zh", "en"] as const) {
  const g = aiGuide(lang, addr, tok);
  assert.ok(g.includes(`${addr}/mcp`));
  assert.ok(g.includes(`Authorization: Bearer ${tok}`));
  assert.ok(!g.includes("${"), "every placeholder filled");
  const masked = aiGuide(lang, addr, "••••");
  assert.ok(!masked.includes(tok));
}
assert.ok(aiGuide("zh", addr, tok).startsWith("请帮我把 AllDayRec 接入你"));
assert.ok(aiGuide("en", addr, tok).startsWith("Please help me connect AllDayRec"));
const zhG = aiGuide("zh", addr, tok),
  enG = aiGuide("en", addr, tok);
assert.ok(zhG.includes(`「${zh.connect.linkTitle}」`) && zhG.includes("公网 HTTPS"));
assert.ok(enG.includes(`"${en.connect.linkTitle}"`) && enG.includes("public HTTPS"));
assert.ok(zhG.includes("到期和过期的待办") && enG.includes("due or overdue"));
assert.ok(!zhG.includes("只发给自己信任") && !enG.includes("send it only"), "no note to the user in the AI's text");
console.log("aiGuide ok");
