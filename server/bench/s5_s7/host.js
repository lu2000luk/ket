// S5-S7 spike host worker (reference for runtime/host, roadmap #47). /invoke loads the posted `code` as a
// dynamic version (LOADER, one isolate per key) and calls its `invoke(args, inv)`; scripts reach Elixir only
// through env.BRIDGE. /health runs on the host event loop, so a CPU-looping isolate starves it (the watchdog signal).
export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    switch (url.pathname) {
      case "/health":
        return Response.json({ boot: env.BOOT });
      case "/invoke": {
        const key = req.headers.get("ket-version-key");
        const { code, args } = await req.json();
        const worker = env.LOADER.get(key, () => ({
          compatibilityDate: "2026-11-01",
          mainModule: "main.js",
          modules: { "main.js": code },
          env: { BRIDGE: env.BRIDGE },
          globalOutbound: null,
        }));
        try {
          const result = await worker
            .getEntrypoint()
            .invoke(args, req.headers.get("ket-invocation"));
          return Response.json({ result });
        } catch (e) {
          return Response.json({ error: String(e.message) }, { status: 500 });
        }
      }
      case "/bridge-load": {
        // S6 closed loop: `c` concurrent callers, `n` bridge round trips, latencies from performance.now().
        const n = Number(url.searchParams.get("n"));
        const c = Number(url.searchParams.get("c"));
        const lat = new Float64Array(n);
        const body = JSON.stringify({ ping: "x".repeat(64) });
        let next = 0;
        const worker = async () => {
          for (let i = next++; i < n; i = next++) {
            const t = performance.now();
            const r = await env.BRIDGE.fetch("http://bridge/bridge/v1/echo", {
              method: "POST",
              headers: { "ket-invocation": "inv_load" },
              body,
            });
            await r.arrayBuffer();
            lat[i] = performance.now() - t;
          }
        };
        const t0 = performance.now();
        await Promise.all(Array.from({ length: c }, worker));
        const secs = (performance.now() - t0) / 1000;
        const sorted = Array.from(lat).sort((a, b) => a - b);
        const q = (p) => sorted[Math.min(n - 1, Math.floor(p * n))] * 1000; // microseconds
        return Response.json({
          n,
          c,
          calls_per_s: n / secs,
          mean_us: (secs * 1e6 * c) / n,
          p50_us: q(0.5),
          p99_us: q(0.99),
          max_us: q(1),
        });
      }
      default:
        return new Response("not found", { status: 404 });
    }
  },
};
