// The bridge emulator of `ket dev` and `@ket/script-test` (03 §15.2): answers the shim's bridge ops (03 §5.4) from
// in-memory state and mocks (`--local`), or proxies them to the server's dev bridge (`--remote`, Op
// `scripts.dev_bridge`). Capabilities are checked against the script's own manifest, as a deploy would grant them.
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";

type Obj = Record<string, unknown>;
export type OpResult =
  | { ok: true; data: unknown }
  | { ok: false; error: { code: string; message: string; details?: unknown } };

export class BridgeError extends Error {
  readonly code: string;
  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

// ───────── mocks ─────────
export interface FetchMock {
  /** exact URL, or a prefix ending in `*` */
  url: string;
  method?: string;
  status?: number;
  headers?: Record<string, string>;
  body?: string | Obj | unknown[];
}
export interface FetchCall {
  method: string;
  url: string;
  headers: Record<string, string>;
  body: string;
}
/** A connector mock: `kind_op` (`sql.query`, `get`, `collection.find`, ...) → result or function of the payload. */
export type ConnectorMock = Record<string, unknown | ((payload: Obj) => unknown)>;
export type OpMock = unknown | ((args: Obj) => unknown);

export interface Model {
  alias: string;
  id?: string;
  provider?: string;
  apiType?: string;
  model?: string;
  usageDescription?: string | null;
  tags?: string[];
  contextWindow?: number;
  pricing?: { inputPerMTokMicros: number; outputPerMTokMicros: number };
}

/** State shared by every invocation of one runtime (a dev session, or a test file). */
export class World {
  kv = new Map<string, Map<string, { v: unknown; ver: number }>>();
  idem = new Map<string, unknown>();
  computed = new Map<string, unknown>();
  secrets: Record<string, string> = {};
  config: Obj = {};
  models: Model[] = [];
  clients: string[] = [];
  connectors: Record<string, ConnectorMock> = {};
  fetchMocks: FetchMock[] = [];
  /** unmocked fetches go to the network (with the loopback/metadata guard); false refuses them */
  passthrough = true;
  ops: Record<string, OpMock> = {};
  users: Record<string, Obj> = {};
  flags: Record<string, unknown> = {};
  /** env-level changes scripts made with `flags.flag(k).setState` */
  flagStates: Record<string, { enabled?: boolean; rollout?: Obj; comment?: string }> = {};
  /** writes become would-do entries (`ket dev --shadow`, live replays) */
  dryRun = false;
  remote?: RemoteBridge;
  /** AI decisions; default: the first candidate (`KET_DEV_AI=remote` sends them to the server) */
  decide?: (args: Obj) => unknown;

  kvOf(user: unknown) {
    const id = userKey(user);
    const m = this.kv.get(id) ?? new Map<string, { v: unknown; ver: number }>();
    this.kv.set(id, m);
    return m;
  }
}

export const userKey = (u: unknown): string =>
  typeof u === "string"
    ? u
    : (u as { app_id?: string })?.app_id
      ? `app:${(u as { app_id: string }).app_id}`
      : "anon";

/** What one invocation did through the bridge, beyond its effects. */
export interface Trace {
  fetches: FetchCall[];
  triggered: { name: string; user?: unknown; props?: unknown; data?: unknown }[];
  wouldDo: Obj[];
  ops: { op: string; args: Obj; ok: boolean }[];
  lateLogs: unknown[];
  lateErrors: unknown[];
}
export const newTrace = (): Trace => ({
  fetches: [],
  triggered: [],
  wouldDo: [],
  ops: [],
  lateLogs: [],
  lateErrors: [],
});

export interface Invocation {
  world: World;
  trace: Trace;
  hook: string;
  /** the `capabilities({...})` manifest of the script */
  capabilities: Obj;
  /** the hook's op allowlist from hooks.json, when known */
  opsAllowed?: string[];
  /** the handler declares `deps` (03 §6.4): its result may be cached, so its bridge is read-only */
  readOnly?: boolean;
}

// ───────── capabilities (Ket.Scripts.Capabilities + Bridge.Catalog, simplified to the manifest) ─────────
const level = (caps: Obj, k: string) => caps[k] as string | undefined;
const rw = (caps: Obj, k: string, need: "read" | "write") =>
  need === "read"
    ? level(caps, k) === "read" || level(caps, k) === "write"
    : level(caps, k) === "write";

function capable(caps: Obj, op: string, args: Obj): string | null {
  if (caps.all === true) return null; // capabilities("all"), R-26: the hook's allowlist still applies
  const deny = (what: string) => `${op} needs capabilities({ ${what} })`;
  switch (op) {
    case "user.kv.get":
      return rw(caps, "kv", "read") ? null : deny('kv: "read"');
    case "user.kv.cas":
    case "user.kv.incr":
      return rw(caps, "kv", "write") ? null : deny('kv: "write"');
    case "users.get":
    case "users.get_props":
    case "users.in_cohort":
    case "users.event_count":
      return rw(caps, "users", "read") || rw(caps, "kv", "read") ? null : deny('users: "read"');
    case "users.set_props":
      return rw(caps, "users", "write") ? null : deny('users: "write"');
    case "events.trigger": {
      const ev = caps.events;
      return ev === "*" || (Array.isArray(ev) && ev.includes(args.name))
        ? null
        : deny(`events: [${JSON.stringify(args.name)}]`);
    }
    case "computed.get":
    case "computed.list":
      return rw(caps, "computed", "read") ? null : deny('computed: "read"');
    case "computed.set":
    case "computed.delete":
      return rw(caps, "computed", "write") ? null : deny('computed: "write"');
    case "appdb.query": {
      const c = (caps.connectors ?? {}) as Record<string, string>;
      return c[String(args.connector)]
        ? null
        : deny(`connectors: { ${JSON.stringify(args.connector)}: "read" }`);
    }
    case "ai.smart_decide":
      return (caps.ai as string[] | undefined)?.includes("decide") ? null : deny('ai: ["decide"]');
    case "ai.complete":
    case "ai.inference":
      return (caps.ai as string[] | undefined)?.includes("complete")
        ? null
        : deny('ai: ["complete"]');
    case "ai.prompts.get":
      return (caps.ai as string[] | undefined)?.includes("prompts")
        ? null
        : deny('ai: ["prompts"]');
    case "flags.override":
      return ["override", "write"].includes(level(caps, "flags") ?? "")
        ? null
        : deny('flags: "override"');
    case "flags.set_state":
      return level(caps, "flags") === "write" ? null : deny('flags: "write"');
    case "jobs.enqueue":
      return caps.jobs === true ? null : deny("jobs: true");
    case "offers.grant":
    case "offers.revoke":
      return caps.offers === true ? null : deny("offers: true");
    case "journeys.enroll":
      return caps.journeys === true ? null : deny("journeys: true");
    case "messages.send":
      return caps.messaging === true ? null : deny("messaging: true");
    case "ket_peers.info":
    case "ket_peers.op":
    case "ket_peers.sql": {
      // whether the Op writes is known by its peer only (--remote checks it)
      const p = (caps.ketPeers ?? {}) as Record<string, string>;
      return p[String(args.peer)]
        ? null
        : deny(`ketPeers: { ${JSON.stringify(args.peer)}: "read" }`);
    }
    case "obs.query":
    case "obs.sources":
    case "obs.logql":
    case "obs.traceql":
      return level(caps, "obs") === "read" ? null : deny('obs: "read"');
    default:
      return null; // config.get, secrets.get, net.fetch, flags.evaluate, log.flush: no capability (R-1)
  }
}

const WRITES = new Set([
  "user.kv.cas",
  "user.kv.incr",
  "users.set_props",
  "events.trigger",
  "computed.set",
  "computed.delete",
  "flags.override",
  "flags.set_state",
  "net.fetch",
  "jobs.enqueue",
  "ai.complete",
  "ai.inference",
  "offers.grant",
  "offers.revoke",
  "journeys.enroll",
  "messages.send",
]);

// what a hook with deps may not do (Ket.Scripts.Bridge.Dispatch cached_allows): writes, ext.call, net.fetch other
// than GET/HEAD; ai.complete and ai.inference are reads there
const cachedWrite = (op: string, args: Obj) =>
  op === "net.fetch"
    ? !["GET", "HEAD"].includes(String(args.method ?? "GET").toUpperCase())
    : op === "ext.call" || (op !== "ai.complete" && op !== "ai.inference" && WRITES.has(op));

/** Runs one bridge op for `inv`. Never throws: failures are `{ok: false, error}` like the server's. */
export async function runOp(inv: Invocation, op: string, args: Obj): Promise<OpResult> {
  try {
    if (op !== "invocation.complete" && op !== "log.flush" && op !== "config.get") {
      if (inv.opsAllowed && !inv.opsAllowed.includes(op))
        throw new BridgeError("forbidden_capability", `${op} is not available in ${inv.hook}`);
      const why = capable(inv.capabilities, op, args);
      if (why) throw new BridgeError("forbidden_capability", why);
      if (inv.readOnly && cachedWrite(op, args))
        throw new BridgeError(
          "read_only_cached_hook",
          `${op} is not available in a hook with deps: its result is cached, so it may only read`,
        );
    }
    const data = await execute(inv, op, args);
    inv.trace.ops.push({ op, args, ok: true });
    return { ok: true, data };
  } catch (e) {
    inv.trace.ops.push({ op, args, ok: false });
    const code = e instanceof BridgeError ? e.code : "unavailable";
    return { ok: false, error: { code, message: (e as Error).message } };
  }
}

async function execute(inv: Invocation, op: string, args: Obj): Promise<unknown> {
  const w = inv.world;
  if (op === "invocation.complete") {
    inv.trace.lateLogs.push(...((args.logs as unknown[]) ?? []));
    inv.trace.lateErrors.push(...((args.errors as unknown[]) ?? []));
    return {};
  }
  if (op === "log.flush") return {};
  // one Op of one Ket peer is mocked as "ket_peers.op:<peer>:<op>", as in scripts.test
  const one = `ket_peers.op:${args.peer}:${args.op}`;
  const mock = op === "ket_peers.op" && one in w.ops ? one : op;
  if (mock in w.ops && op !== "ai.smart_decide") {
    const m = w.ops[mock];
    return typeof m === "function" ? await (m as (a: Obj) => unknown)(args) : m;
  }
  if (op === "secrets.get") return { value: secret(w, String(args.name)) };
  if (op === "config.get") return { v: 1, vars: w.config, models: models(w), clients: w.clients };
  if (op === "net.fetch") return netFetch(inv, args);
  if (w.remote && !(w.dryRun && WRITES.has(op))) return w.remote.call(inv, op, args);
  if (w.dryRun && WRITES.has(op)) return wouldDo(inv, op, args);
  switch (op) {
    case "user.kv.get": {
      const kv = w.kvOf(args.user);
      const values: Obj = {};
      for (const k of (args.keys as string[]) ?? []) {
        const c = kv.get(k);
        if (c) values[k] = { v: c.v, ver: c.ver };
      }
      return { values };
    }
    case "user.kv.cas": {
      const key = String(args.key);
      if (key.startsWith("$"))
        throw new BridgeError("invalid_input", "reserved_key: keys starting with $ are Ket's");
      return idempotent(w, args.idem, () => {
        const kv = w.kvOf(args.user);
        const cur = kv.get(key);
        if ("expect_ver" in args && (args.expect_ver ?? null) !== (cur?.ver ?? null))
          return { ok: false, ver: cur?.ver };
        const ver = (cur?.ver ?? 0) + 1;
        if (args.value === null || args.value === undefined) kv.delete(key);
        else kv.set(key, { v: args.value, ver });
        return { ok: true, ver };
      });
    }
    case "user.kv.incr":
      return idempotent(w, args.idem, () => {
        const kv = w.kvOf(args.user);
        const cur = kv.get(String(args.key));
        const value =
          (typeof cur?.v === "number" ? cur.v : 0) + (typeof args.by === "number" ? args.by : 1);
        const ver = (cur?.ver ?? 0) + 1;
        kv.set(String(args.key), { v: value, ver });
        return { value, ver };
      });
    case "events.trigger":
      inv.trace.triggered.push({
        name: String(args.name),
        user: args.user,
        props: args.props,
        data: args.data,
      });
      return { id: args.id };
    case "users.get": {
      const ref = (args.ref ?? {}) as { id?: string; app_id?: string };
      return (
        w.users[ref.id ?? ""] ?? Object.values(w.users).find((u) => u.appId === ref.app_id) ?? null
      );
    }
    case "users.set_props": {
      const id = userKey(args.user);
      const u = w.users[id] ?? { id, props: {} };
      w.users[id] = u;
      const props = (u.props ?? {}) as Obj;
      u.props = props;
      for (const [k, v] of Object.entries((args.set ?? {}) as Obj)) props[k] = v;
      for (const [k, v] of Object.entries((args.set_once ?? {}) as Obj))
        if (!(k in props)) props[k] = v;
      for (const k of (args.unset as string[]) ?? []) delete props[k];
      return {};
    }
    case "computed.get":
      return { value: w.computed.get(ckey(args)) };
    case "computed.set":
      w.computed.set(ckey(args), args.value);
      return { version: 1 };
    case "computed.delete":
      return { deleted: w.computed.delete(ckey(args)) };
    case "computed.list":
      return { keys: [...w.computed.keys()] };
    case "flags.evaluate": {
      const key = String(args.key);
      const o = args.user ? liveOverride(w, args.user, key) : undefined;
      if (o)
        return {
          key,
          value: o.variant,
          variant: o.variant,
          reason: "TARGETING_MATCH",
          reasonDetail: "OVERRIDE",
        };
      if (w.flagStates[key]?.enabled === false)
        return { key, value: null, variant: null, reason: "DISABLED" };
      const value = key in w.flags ? w.flags[key] : null;
      return { key, value, variant: typeof value === "string" ? value : null, reason: "ket dev" };
    }
    case "flags.override": {
      const kv = w.kvOf(args.user);
      const key = `$flags.${args.key}`;
      if (args.variant == null) kv.delete(key);
      else {
        const ttl = typeof args.ttl_ms === "number" ? args.ttl_ms : null;
        const v = { variant: args.variant, expiresAt: ttl && Date.now() + ttl };
        kv.set(key, { v, ver: (kv.get(key)?.ver ?? 0) + 1 });
      }
      return {};
    }
    case "flags.get_override":
      return { override: liveOverride(w, args.user, String(args.key)) ?? null };
    case "flags.set_state": {
      // like the server: a comment is required and something must change; the state is kept for flags.evaluate
      if (typeof args.comment !== "string" || args.comment === "")
        throw new BridgeError("invalid_input", "setState needs a comment");
      if (args.enabled === undefined && args.rollout === undefined)
        throw new BridgeError("invalid_input", "pass enabled and/or rollout");
      const key = String(args.key);
      if (!(key in w.flags)) throw new BridgeError("not_found", `flag ${key} not found`);
      // shortcut: allow_script_control and require_approval are not modelled; the server can still refuse with 403
      const s = { ...w.flagStates[key] };
      if (typeof args.enabled === "boolean") s.enabled = args.enabled;
      if (args.rollout) s.rollout = args.rollout as Obj;
      s.comment = args.comment;
      w.flagStates[key] = s;
      return {};
    }
    case "ai.smart_decide": {
      // like the server, a decision that misses its timeout (default 300 ms) is "no decision" (deadline_exceeded)
      const ms = typeof args.timeout_ms === "number" ? args.timeout_ms : 300;
      const mock = w.ops[op];
      const pick: Promise<unknown> =
        op in w.ops
          ? Promise.resolve(
              typeof mock === "function" ? (mock as (a: Obj) => unknown)(args) : mock,
            ).then((d) => (d as Obj | null)?.choice)
          : Promise.resolve(
              w.decide
                ? w.decide(args)
                : ((args.candidates ?? args.labels) as unknown[] | undefined)?.[0],
            );
      let timer: NodeJS.Timeout | undefined;
      const late = new Promise<never>((_, fail) => {
        timer = setTimeout(
          () => fail(new BridgeError("deadline_exceeded", `smartDecide took over ${ms} ms`)),
          ms,
        );
      });
      try {
        return { choice: (await Promise.race([pick, late])) ?? null };
      } finally {
        clearTimeout(timer);
      }
    }
    case "appdb.query": {
      const c = w.connectors[String(args.connector)];
      if (!c)
        throw new BridgeError(
          "not_found",
          `connector ${JSON.stringify(args.connector)} is not mocked (mockConnector)`,
        );
      const kindOp = String(args.kind_op);
      if (!(kindOp in c))
        throw new BridgeError(
          "connector_error",
          `connector mock ${args.connector} has no ${kindOp}`,
        );
      const h = c[kindOp];
      return typeof h === "function"
        ? await (h as (p: Obj) => unknown)((args.payload ?? {}) as Obj)
        : h;
    }
    default:
      throw new BridgeError(
        "unavailable",
        `${op} is not emulated locally; mock it (ops: { "${op}": ... }) or use --remote`,
      );
  }
}

// a per-user override whose ttl_ms has passed is gone, like the server's
function liveOverride(w: World, user: unknown, key: string): Obj | undefined {
  const o = w.kvOf(user).get(`$flags.${key}`)?.v as Obj | undefined;
  return o && typeof o.expiresAt === "number" && o.expiresAt <= Date.now() ? undefined : o;
}

const ckey = (a: Obj) => `${a.key}\u0000${a.user ? userKey(a.user) : ""}`;

function idempotent(w: World, idem: unknown, f: () => unknown) {
  if (typeof idem !== "string") return f();
  if (!w.idem.has(idem)) w.idem.set(idem, f());
  return w.idem.get(idem);
}

function secret(w: World, name: string): string {
  if (!(name in w.secrets))
    throw new BridgeError(
      "not_found",
      `secret ${name} is not set (add it to .env.local or secrets: {...})`,
    );
  return w.secrets[name];
}

// `id` is the late-bound alias placeholder (R-27); a configured `id` is the alias's target, shown as resolvedId
function models(w: World) {
  return w.models.map((m) => ({
    provider: m.provider ?? "local",
    apiType: m.apiType ?? "openai",
    model: m.model ?? m.alias,
    usageDescription: m.usageDescription ?? null,
    tags: m.tags ?? [],
    contextWindow: m.contextWindow ?? 128_000,
    pricing: m.pricing ?? { inputPerMTokMicros: 0, outputPerMTokMicros: 0 },
    ...m,
    id: `$$ket:alias=${m.alias}`,
    resolvedId: m.id ?? `mdl_${m.alias}`,
  }));
}

function wouldDo(inv: Invocation, op: string, args: Obj) {
  const kv = inv.world.kvOf(args.user);
  const cur = kv.get(String(args.key));
  let entry: Obj;
  let data: unknown = {};
  switch (op) {
    case "user.kv.cas":
      entry = {
        op: args.value == null ? "kv.delete" : "kv.set",
        key: args.key,
        from: cur?.v ?? null,
        to: args.value ?? null,
      };
      data = { ok: true, ver: (cur?.ver ?? 0) + 1 };
      break;
    case "user.kv.incr": {
      const to =
        (typeof cur?.v === "number" ? cur.v : 0) + (typeof args.by === "number" ? args.by : 1);
      entry = { op: "kv.incr", key: args.key, from: cur?.v ?? null, to };
      data = { value: to, ver: (cur?.ver ?? 0) + 1 };
      break;
    }
    case "events.trigger":
      entry = { op, name: args.name, props: args.props ?? {} };
      data = { id: args.id };
      break;
    default:
      entry = { op, args };
  }
  inv.trace.wouldDo.push(entry);
  return data;
}

// ───────── net.fetch ─────────
const SECRET_REF = /https:\/\/ket-secret\.invalid\/([A-Za-z0-9_.:-]+)/g;

async function netFetch(inv: Invocation, args: Obj) {
  const w = inv.world;
  const sub = (s: string) => s.replace(SECRET_REF, (_m, name: string) => secret(w, name));
  const url = sub(String(args.url_ref ?? ""));
  const method = String(args.method ?? "GET").toUpperCase();
  const headers: Record<string, string> = {};
  for (const [k, v] of Object.entries((args.headers ?? {}) as Record<string, string>))
    headers[k.toLowerCase()] = sub(String(v));
  const raw = args.body_b64 ? Buffer.from(String(args.body_b64), "base64") : undefined;
  const call: FetchCall = { method, url, headers, body: raw ? raw.toString("utf8") : "" };
  inv.trace.fetches.push(call);
  const mock = w.fetchMocks.find(
    (m) =>
      (m.method === undefined || m.method.toUpperCase() === method) &&
      (m.url.endsWith("*") ? url.startsWith(m.url.slice(0, -1)) : m.url === url),
  );
  if (w.dryRun)
    inv.trace.wouldDo.push({
      op: "net.fetch",
      method,
      url: String(args.url_ref),
      body_preview: call.body.slice(0, 256),
    });
  if (mock) {
    const body =
      mock.body === undefined
        ? ""
        : typeof mock.body === "string"
          ? mock.body
          : JSON.stringify(mock.body);
    const h = {
      ...(typeof mock.body === "object" ? { "content-type": "application/json" } : {}),
      ...mock.headers,
    };
    return {
      status: mock.status ?? 200,
      headers: h,
      body_b64: Buffer.from(body).toString("base64"),
    };
  }
  if (w.dryRun) return { status: 200, headers: {}, body_b64: "" };
  if (!w.passthrough)
    throw new BridgeError("forbidden_capability", `no fetch mock matches ${method} ${url}`);
  await guard(url);
  const res = await fetch(url, {
    method,
    headers,
    body: raw && method !== "GET" && method !== "HEAD" ? raw : undefined,
    redirect: (args.redirect as "follow" | "manual" | "error" | undefined) ?? "follow",
    signal: AbortSignal.timeout(typeof args.timeout_ms === "number" ? args.timeout_ms : 10_000),
  });
  const body = Buffer.from(await res.arrayBuffer());
  return {
    status: res.status,
    headers: Object.fromEntries(res.headers),
    body_b64: body.toString("base64"),
  };
}

/** Loopback, link-local and cloud metadata targets are refused, as on the server (03 §5.5); private ranges pass (OD-29). */
export async function guard(url: string) {
  const u = new URL(url);
  if (u.protocol !== "https:" && u.protocol !== "http:")
    throw new BridgeError("forbidden_capability", `scheme ${u.protocol} is not allowed`);
  const host = u.hostname.replace(/^\[|\]$/g, "");
  const addrs = isIP(host)
    ? [host]
    : (await lookup(host, { all: true }).catch(() => [])).map((a) => a.address);
  for (const a of addrs)
    if (
      /^(127\.|0\.|169\.254\.|::1$|::$|fe80:|::ffff:127\.|100\.100\.100\.200$|fd00:ec2::254$)/i.test(
        a,
      )
    )
      throw new BridgeError(
        "forbidden_capability",
        `egress to ${host} (${a}) is refused: loopback, link-local and metadata addresses are blocked`,
      );
}

// ───────── --remote ─────────
export interface RemoteBridge {
  call(inv: Invocation, op: string, args: Obj): Promise<unknown>;
}

/** `--remote`: every op goes to Op `scripts.dev_bridge` of `envId` (production envs answer would-do for writes). */
export function remoteBridge(
  api: { call(name: string, input: Obj): Promise<unknown> },
  envId: string,
): RemoteBridge {
  return {
    async call(inv, op, args) {
      const r = (await api.call("scripts.dev_bridge", {
        env_id: envId,
        op,
        args,
        capabilities: inv.capabilities,
        hook: inv.hook,
      })) as {
        ok: boolean;
        data?: unknown;
        error?: { code: string; message: string };
        would_do?: Obj[];
      };
      inv.trace.wouldDo.push(...(r.would_do ?? []));
      if (!r.ok)
        throw new BridgeError(
          r.error?.code ?? "unavailable",
          r.error?.message ?? "dev bridge failed",
        );
      return r.data;
    },
  };
}
