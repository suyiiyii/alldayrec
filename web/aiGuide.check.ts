// node --experimental-strip-types web/aiGuide.check.ts: the 引导语 carries the address, the MCP endpoint and the token
// as given (the page passes a mask to show it, the real token to copy it), in the page's language.
import assert from "node:assert/strict";
import { aiGuide } from "./src/lib/aiGuide.ts";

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
console.log("aiGuide ok");
