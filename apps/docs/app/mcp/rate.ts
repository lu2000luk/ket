// Per-IP token bucket for the Docker server's MCP (30 §10.1: 10 req/s per IP, as `KET_MCP_PUBLIC_DOCS`). Static
// hosts rate-limit at the platform; a function's isolate keeps its own small bucket set.

export function limiter(perSecond = 10, burst = perSecond, now: () => number = Date.now) {
  const buckets = new Map<string, { at: number; tokens: number }>();
  return (key: string): boolean => {
    const t = now();
    if (buckets.size > 10_000)
      for (const [k, b] of buckets) if ((t - b.at) / 1000 >= burst / perSecond) buckets.delete(k);
    const b = buckets.get(key) ?? { at: t, tokens: burst };
    b.tokens = Math.min(burst, b.tokens + ((t - b.at) / 1000) * perSecond);
    b.at = t;
    buckets.set(key, b);
    if (b.tokens < 1) return false;
    b.tokens -= 1;
    return true;
  };
}

/** The client's address as the nearest proxy saw it (Ket's `/docs` proxy or an Ingress appends it).
 * shortcut: without a proxy header every client shares the "direct" bucket; read the socket address if the image
 * ever serves clients directly. */
export function clientKey(headers: Headers): string {
  const xff = headers.get("x-forwarded-for");
  const last = xff?.split(",").pop()?.trim();
  return last || headers.get("x-real-ip")?.trim() || "direct";
}
