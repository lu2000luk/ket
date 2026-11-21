// Minimal host worker (roadmap #46): GET /health and POST /invoke per 03 §4.1, one isolate per version key.
// Roadmap #47 replaces it with the full host (bridge client, Egress, tails, prewarm, manifest; 03 §4.2).
// Bundles come from the bridge: GET /bridge/v1/bundle/<key> -> {mainModule, modules}.
const loaded = new Set();
const failed = new Set(); // keys whose bundle fetch failed: answered 422

function load(env, key) {
  return env.LOADER.get(key, async () => {
    const res = await env.KET_BRIDGE.fetch(
      `http://bridge/bridge/v1/bundle/${encodeURIComponent(key)}`,
    );
    if (!res.ok) {
      failed.add(key);
      throw new Error(`bundle fetch answered ${res.status}`);
    }
    const { mainModule, modules } = await res.json();
    return { compatibilityDate: env.PROC.compat, mainModule, modules, globalOutbound: null };
  });
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/health") {
      return Response.json({ boot: env.PROC.boot, isolates: loaded.size });
    }
    if (url.pathname !== "/invoke" || req.method !== "POST") {
      return new Response("not found", { status: 404 });
    }
    const key = req.headers.get("ket-version-key");
    const ms = Number(req.headers.get("ket-deadline-ms"));
    const body = await req.json();
    const call = {
      hook: req.headers.get("ket-hook"),
      inv: req.headers.get("ket-invocation"),
      deadline: Date.now() + ms,
      ...body,
    };
    let timer;
    const expired = new Promise((resolve) => {
      timer = setTimeout(() => resolve(null), ms);
    });
    try {
      // a CPU-bound handler never yields, so this timer cannot fire: the Elixir watchdog kills the process
      const out = await Promise.race([load(env, key).getEntrypoint().invoke(call), expired]);
      if (out === null) {
        return Response.json({ error: { name: "DeadlineExceeded" } }, { status: 504 });
      }
      loaded.add(key);
      return Response.json(out);
    } catch (e) {
      if (failed.has(key)) {
        return Response.json({ error: { name: "LoadError", message: e.message } }, { status: 422 });
      }
      return Response.json({ error: { name: e.name, message: e.message, stack: e.stack } });
    } finally {
      clearTimeout(timer);
    }
  },
};
