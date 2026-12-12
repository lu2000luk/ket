// Per-IP token bucket for the Docker server's MCP (30 §10.1: 10 req/s per IP, as `KET_MCP_PUBLIC_DOCS`). Static
// hosts rate-limit at the platform; a function's isolate keeps its own small bucket set.

const MAX_KEYS = 10_000;

export function limiter(perSecond = 10, burst = perSecond, now: () => number = Date.now) {
  const buckets = new Map<string, { at: number; tokens: number }>();
  let swept = 0;
  return (key: string): boolean => {
    const t = now();
    // sweep full buckets at most once a second, then drop the oldest inserted keys past the cap
    if (buckets.size > MAX_KEYS && t - swept >= 1000) {
      swept = t;
      for (const [k, b] of buckets) if ((t - b.at) / 1000 >= burst / perSecond) buckets.delete(k);
    }
    for (const k of buckets.keys()) {
      if (buckets.size <= MAX_KEYS) break;
      buckets.delete(k);
    }
    const b = buckets.get(key) ?? { at: t, tokens: burst };
    b.tokens = Math.min(burst, b.tokens + ((t - b.at) / 1000) * perSecond);
    b.at = t;
    buckets.set(key, b);
    if (b.tokens < 1) return false;
    b.tokens -= 1;
    return true;
  };
}

/** The client's address as the `hops`-th proxy from the server saw it (`DOCS_MCP_PROXY_HOPS`, default 1: Ket's
 * `/docs` proxy or an Ingress appends it). `0` trusts no header: when the image is reachable directly a client
 * could pick any `X-Forwarded-For` key per request.
 * shortcut: without a trusted header every client shares the "direct" bucket; read the socket address if the image
 * ever serves clients directly. */
export function clientKey(headers: Headers, hops = 1): string {
  if (hops < 1) return "direct";
  const xff = headers.get("x-forwarded-for")?.split(",") ?? [];
  const seen = xff.length >= hops ? xff[xff.length - hops]?.trim() : undefined;
  return seen || (hops === 1 && headers.get("x-real-ip")?.trim()) || "direct";
}
