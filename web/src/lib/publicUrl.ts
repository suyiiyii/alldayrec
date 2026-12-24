// Public HTTPS check for /connect's Web / Cloud AI tab: cloud agents can only reach a public HTTPS endpoint,
// so loopback, unspecified, LAN, CGNAT, link-local, unique-local, IPv4-mapped private IPv6 and .local
// hostnames are rejected here (while the Local / Desktop Agent tab still allows creating read-only links).

function isPrivateIpv4(a: number, b: number): boolean {
  return (
    a === 0 ||
    a === 10 ||
    a === 127 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168)
  );
}

function parseIpv6(raw: string): number[] | null {
  const halves = raw.split("::");
  if (halves.length > 2) return null;
  const parsePart = (part: string): number[] | null => {
    if (!part) return [];
    const out: number[] = [];
    for (const seg of part.split(":")) {
      if (/^\d+\.\d+\.\d+\.\d+$/.test(seg)) {
        const octets = seg.split(".").map(Number);
        if (octets.some((n) => n < 0 || n > 255)) return null;
        out.push((octets[0] << 8) | octets[1], (octets[2] << 8) | octets[3]);
      } else if (/^[0-9a-f]{1,4}$/i.test(seg)) {
        out.push(parseInt(seg, 16));
      } else {
        return null;
      }
    }
    return out;
  };
  const left = parsePart(halves[0]);
  const right = halves.length === 2 ? parsePart(halves[1]) : [];
  if (!left || !right) return null;
  if (halves.length === 1) return left.length === 8 ? left : null;
  const missing = 8 - left.length - right.length;
  if (missing < 1) return null;
  return [...left, ...Array<number>(missing).fill(0), ...right];
}

export function isPublicHttpsUrl(raw: string): boolean {
  if (!raw) return false;
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    return false;
  }
  if (u.protocol !== "https:") return false;
  const h = u.hostname.toLowerCase().replace(/^\[|\]$/g, "").replace(/\.+$/, "");
  if (!h || h === "localhost" || h.endsWith(".localhost") || h.endsWith(".local")) {
    return false;
  }
  if (/^\d+\.\d+\.\d+\.\d+$/.test(h)) {
    const [a, b] = h.split(".").map(Number);
    return !isPrivateIpv4(a, b);
  }
  if (h.includes(":")) {
    const w = parseIpv6(h);
    if (!w) return false;
    // unspecified (::) and loopback (::1)
    if (w.slice(0, 7).every((x) => x === 0) && (w[7] === 0 || w[7] === 1)) return false;
    // IPv4-mapped IPv6 (::ffff:0:0/96): re-evaluate the mapped IPv4 address
    if (w.slice(0, 5).every((x) => x === 0) && w[5] === 0xffff) {
      return !isPrivateIpv4(w[6] >> 8, w[6] & 0xff);
    }
    // link-local (fe80::/10 -> fe80..febf) and unique-local (fc00::/7 -> fc00..fdff)
    if ((w[0] & 0xffc0) === 0xfe80 || (w[0] & 0xfe00) === 0xfc00) return false;
  }
  return true;
}
