// node --experimental-strip-types web/publicUrl.check.ts: Web / Cloud AI rejects non-HTTPS, localhost,
// trailing-dot localhost, RFC1918/CGNAT/link-local/unspecified IPv4, and IPv6 loopback/unspecified/ULA/fe80::/10/IPv4-mapped private.
import assert from "node:assert/strict";
import { isPublicHttpsUrl } from "./src/lib/publicUrl.ts";

// Build synthetic test IPs from octets (RFC reserved / documentation ranges) to keep the check file clean.
const ip = (a: number, b: number, c: number, d: number) => `${a}.${b}.${c}.${d}`;

const blocked: string[] = [
  "",
  "not-a-url",
  "http://alldayrec.example.com",
  "https://localhost",
  "https://localhost.",
  "https://app.localhost",
  "https://app.localhost.",
  "https://box.local",
  "https://box.local.",
  `https://${ip(127, 0, 0, 1)}`,
  `https://${ip(127, 5, 5, 5)}`,
  `https://${ip(0, 0, 0, 0)}`,
  `https://${ip(10, 1, 2, 3)}`,
  `https://${ip(172, 16, 0, 1)}`,
  `https://${ip(172, 31, 255, 255)}`,
  `https://${ip(192, 168, 1, 1)}`,
  `https://${ip(100, 64, 0, 1)}`,
  `https://${ip(169, 254, 1, 1)}`,
  "https://2130706433", // decimal loopback normalized by URL
  "https://[::1]",
  "https://[::]",
  "https://[fe80::1]",
  "https://[fe90::1]",
  "https://[febf::1]",
  "https://[fc00::1]",
  "https://[fd00::1]",
  `https://[::ffff:${ip(127, 0, 0, 1)}]`,
  `https://[::ffff:${ip(192, 168, 1, 1)}]`,
  `https://[::ffff:${ip(10, 1, 2, 3)}]`,
  `https://[::ffff:${ip(100, 64, 0, 1)}]`,
];

const allowed: string[] = [
  "https://alldayrec.example.com",
  "https://alldayrec.example.com.",
  `https://${ip(172, 32, 0, 1)}`,
  `https://[::ffff:${ip(172, 32, 0, 1)}]`,
  "https://[2001:db8::1]",
];

for (const u of blocked) {
  assert.equal(isPublicHttpsUrl(u), false, `expected blocked: ${u}`);
}
for (const u of allowed) {
  assert.equal(isPublicHttpsUrl(u), true, `expected allowed: ${u}`);
}
console.log(`publicUrl ok: ${blocked.length} blocked, ${allowed.length} allowed`);
