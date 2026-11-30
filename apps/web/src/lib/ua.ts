// Display helpers for an event's device context: a user-agent string split into tokens for light highlighting,
// a small client-side parse (display only: ingest's Ket.Ingest.UA fills the stored columns), and a country code
// as flag + name. No UA library in the bundle.

export type UaToken = { kind: "product" | "version" | "platform" | "text"; text: string };

/** `Name/1.2 (platform; …) Other/3` → product, version, platform and text tokens, in order (lossless). */
export function uaTokens(ua: string): UaToken[] {
  const out: UaToken[] = [];
  const re = /(\([^)]*\))|([A-Za-z][\w.-]*)(\/[\w.]+)?/g;
  let at = 0;
  for (const m of ua.matchAll(re)) {
    const i = m.index ?? 0;
    if (i > at) out.push({ kind: "text", text: ua.slice(at, i) });
    if (m[1]) out.push({ kind: "platform", text: m[1] });
    else if (m[3]) {
      out.push({ kind: "product", text: m[2] });
      out.push({ kind: "version", text: m[3] });
    } else out.push({ kind: "text", text: m[2] });
    at = i + m[0].length;
  }
  if (at < ua.length) out.push({ kind: "text", text: ua.slice(at) });
  return out;
}

export interface UaSummary {
  browser?: string;
  browserVersion?: string;
  os?: string;
  osVersion?: string;
  device?: string;
  type?: "mobile" | "tablet" | "desktop";
}

const v = (s: string | undefined) => s?.replace(/_/g, ".");

/** The common browsers, OSes and devices; unknown parts stay undefined. */
export function parseUa(ua: string): UaSummary {
  const r: UaSummary = {};
  const b =
    ua.match(/(Edg|OPR|SamsungBrowser|Firefox|FxiOS|CriOS)\/([\d.]+)/) ??
    ua.match(/(Chrome)\/([\d.]+)/) ??
    (/Safari\//.test(ua) ? ua.match(/(Version)\/([\d.]+)/) : null);
  if (b) {
    const names: Record<string, string> = {
      Edg: "Edge",
      OPR: "Opera",
      SamsungBrowser: "Samsung Internet",
      FxiOS: "Firefox",
      CriOS: "Chrome",
      Version: "Safari",
    };
    r.browser = names[b[1]] ?? b[1];
    r.browserVersion = b[2].split(".")[0];
  }
  const ios = ua.match(/(iPhone|iPad|iPod).*? OS ([\d_]+)/);
  const android = ua.match(/Android ([\d.]+)(?:; ([^;)]+))?/);
  if (ios) {
    r.os = ios[1] === "iPad" ? "iPadOS" : "iOS";
    r.osVersion = v(ios[2]);
    r.device = ios[1];
    r.type = ios[1] === "iPad" ? "tablet" : "mobile";
  } else if (android) {
    r.os = "Android";
    r.osVersion = android[1];
    r.device = android[2]?.trim() || undefined;
    r.type = /Mobile/.test(ua) ? "mobile" : "tablet";
  } else if (/Windows NT/.test(ua)) {
    r.os = "Windows";
    r.type = "desktop";
  } else if (/Mac OS X/.test(ua)) {
    r.os = "macOS";
    r.type = "desktop";
  } else if (/Linux/.test(ua)) {
    r.os = "Linux";
    r.type = "desktop";
  }
  return r;
}

/** "Safari 18 · iOS 18.0 · iPhone (mobile)": the parts that are known. */
export function uaLine(s: UaSummary): string {
  const join = (a?: string, b?: string) => [a, b].filter(Boolean).join(" ");
  const device = s.device ? `${s.device}${s.type ? ` (${s.type})` : ""}` : s.type;
  return [join(s.browser, s.browserVersion), join(s.os, s.osVersion), device]
    .filter(Boolean)
    .join(" · ");
}

/** An ISO 3166-1 alpha-2 code as its flag emoji and English name ("BR" → "🇧🇷 Brazil"); the code when unknown. */
export function countryLabel(code: string): { flag: string; name: string } {
  const c = code.toUpperCase();
  if (!/^[A-Z]{2}$/.test(c)) return { flag: "", name: code };
  const flag = String.fromCodePoint(...[...c].map((ch) => 0x1f1e6 + ch.charCodeAt(0) - 65));
  let name = c;
  try {
    name = new Intl.DisplayNames(["en"], { type: "region" }).of(c) ?? c;
  } catch {
    // an old engine without DisplayNames: the code
  }
  return { flag, name };
}

/** Property keys whose string value is a user agent. */
export const UA_KEYS = new Set(["$user_agent", "user_agent", "ua", "userAgent"]);
