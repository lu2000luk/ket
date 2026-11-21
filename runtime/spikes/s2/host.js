// S2 spike host worker (reference for runtime/host, roadmap #47). Plain JS because workerd loads
// it as-is. One isolate per version key via LOADER.get; each version gets loopback bindings
// (ctx.exports) as env/globalOutbound/tails, and each invocation gets an RpcTarget argument.
import { RpcTarget, WorkerEntrypoint } from "cloudflare:workers";

// Keys this process has asked LOADER for; workerd does not expose its own map.
const loaded = new Set();
const tailEvents = [];

// Script env.KET (with props) and env.KET_BARE (no props).
export class Bridge extends WorkerEntrypoint {
  whoami() {
    return { props: this.ctx.props ?? null };
  }
}

// Script globalOutbound: a plain fetch() in the script lands here instead of the network.
export class Egress extends WorkerEntrypoint {
  fetch(req) {
    return Response.json({ egress: true, url: req.url, props: this.ctx.props ?? null });
  }
}

export class Tail extends WorkerEntrypoint {
  tail(events) {
    for (const e of events) {
      tailEvents.push({ props: this.ctx.props, cpuTime: e.cpuTime, wallTime: e.wallTime });
    }
  }
}

// Per-invocation handle passed as an RPC argument; its stub is valid for that call only.
class Invocation extends RpcTarget {
  constructor(inv) {
    super();
    this.inv = inv;
    this.logs = [];
  }
  log(msg) {
    this.logs.push(String(msg));
  }
  echo(value) {
    return { inv: this.inv, value };
  }
}

function load(env, ctx, key) {
  loaded.add(key);
  return env.LOADER.get(key, async () => {
    // Bundles come from the bridge (Elixir in production), so a cold load includes this fetch.
    const res = await env.BRIDGE.fetch(`http://bridge/bundle/${encodeURIComponent(key)}`);
    if (!res.ok) throw new Error(`bundle ${key}: ${res.status}`);
    const bundle = await res.json();
    const props = { key };
    return {
      compatibilityDate: "2026-11-01",
      mainModule: bundle.mainModule,
      modules: bundle.modules,
      limits: bundle.limits,
      env: {
        KET: ctx.exports.Bridge({ props }),
        // No props means an empty options object; a bare Bridge() call throws a TypeError
        // ("parameter 1 is not of type 'Options'"). bareNoArgs exists to pin that in the test.
        KET_BARE: bundle.bareNoArgs ? ctx.exports.Bridge() : ctx.exports.Bridge({}),
        BRIDGE: env.BRIDGE, // fallback path: plain service binding to the external bridge
      },
      globalOutbound: ctx.exports.Egress({ props }),
      tails: [ctx.exports.Tail({ props })],
    };
  });
}

export default {
  async fetch(req, env, ctx) {
    const url = new URL(req.url);
    const key = req.headers.get("ket-version-key");
    switch (url.pathname) {
      case "/health":
        return Response.json({ loaded: loaded.size });
      case "/tails":
        return Response.json(tailEvents.splice(0));
      case "/net": // the host's own fetch goes through globalOutbound = deny-all
        return fetch(url.searchParams.get("url")).then(
          (r) => Response.json({ status: r.status }),
          (e) => Response.json({ error: e.message }),
        );
      case "/invoke": {
        const handle = new Invocation(req.headers.get("ket-invocation"));
        try {
          const result = await load(env, ctx, key)
            .getEntrypoint()
            .invoke(await req.json(), handle);
          return Response.json({ result, logs: handle.logs });
        } catch (e) {
          return Response.json({ error: { name: e.name, message: e.message } }, { status: 500 });
        }
      }
      case "/evict": {
        // OSS workerd never evicts a named worker on its own (server/server/loader.rs); the only
        // way out of the loader map is the isolate aborting, so the version aborts itself.
        if (!loaded.delete(key)) return Response.json({ evicted: false });
        const err = await env.LOADER.get(key, () => {
          throw new Error("evict: not loaded");
        })
          .getEntrypoint()
          .evict()
          .then(
            () => null,
            (e) => e.message,
          );
        return Response.json({ evicted: true, err });
      }
      default:
        return new Response("not found", { status: 404 });
    }
  },
};
