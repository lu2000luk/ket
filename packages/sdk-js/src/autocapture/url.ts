// 02 §3.1: query params that are stripped from every captured URL.
const DENY = new Set(["token", "code", "password", "email"]);

/** Removes denylisted query params; unparseable input is returned unchanged. */
export function cleanUrl(href: string): string {
  if (!href) return href;
  try {
    const u = new URL(href, location.href);
    const drop = [...u.searchParams.keys()].filter((k) => DENY.has(k.toLowerCase()));
    if (!drop.length) return href;
    for (const k of drop) u.searchParams.delete(k);
    return u.href;
  } catch {
    return href;
  }
}

const UTM = ["utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term"];

/** 02 §3.6 first-touch user properties, sent with `set_once` on the first pageview. */
export function firstTouch(url: string, referrer: string): Record<string, string> {
  const out: Record<string, string> = {
    $initial_current_url: url,
    $initial_referrer: referrer || "$direct",
    $initial_referring_domain: "$direct",
  };
  try {
    if (referrer) out.$initial_referring_domain = new URL(referrer).hostname;
  } catch {
    // Not a URL: keep "$direct".
  }
  try {
    const q = new URL(url).searchParams;
    for (const k of UTM) {
      const v = q.get(k);
      if (v) out[`$initial_${k}`] = v;
    }
  } catch {
    // No query to read.
  }
  return out;
}
