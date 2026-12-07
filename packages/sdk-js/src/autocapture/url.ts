// 02 §3.1: params stripped from every captured URL, plus any `*token*` / `*password*` / `*secret*`
// key (access_token, id_token, reset_token, ...), in the query and in a `#k=v` fragment (OAuth).
const DENY = new Set(["token", "code", "password", "email"]);
const denied = (k: string) => DENY.has(k.toLowerCase()) || /token|password|secret/i.test(k);

const cleanParams = (p: URLSearchParams) => {
  const drop = [...p.keys()].filter(denied);
  for (const k of drop) p.delete(k);
  return drop.length > 0;
};

/**
 * Removes denylisted query and fragment params; a `mailto:` / `tel:` URL keeps only its scheme
 * (the rest is an address). Unparseable input is returned unchanged.
 */
export function cleanUrl(href: string): string {
  if (!href) return href;
  const scheme = /^\s*(mailto|tel|sms):/i.exec(href);
  if (scheme) return `${scheme[1].toLowerCase()}:`;
  try {
    const u = new URL(href, location.href);
    let changed = cleanParams(u.searchParams);
    if (u.hash.includes("=")) {
      const h = new URLSearchParams(u.hash.slice(1));
      if (cleanParams(h)) {
        u.hash = h.toString();
        changed = true;
      }
    }
    return changed ? u.href : href;
  } catch {
    return href;
  }
}

const UTM = ["utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term"];

/**
 * 02 §3.6 first-touch user properties, sent with `set_once` on the first pageview; a referral share link's
 * `ket_ref` (05 §14.1) becomes `$referred_by`.
 */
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
    const ref = q.get("ket_ref");
    if (ref) out.$referred_by = ref.toUpperCase();
  } catch {
    // No query to read.
  }
  return out;
}
