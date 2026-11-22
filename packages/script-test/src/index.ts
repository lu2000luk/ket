// @ket/script-test (03 §15.3): run a Ket script's hooks in a local workerd (the CLI's), with fixtures and mocks.
//
//   const fetches = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
//   const r = await invoke("crash.report", fixtures.crash({ client: "server" }), { secrets: { alertsWebhook: "…" } });
//   expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
//
// The script under test: `invoke(..., { script })`, `configure({ script })`, or KET_SCRIPT (set per test file by
// `ket scripts test`: `foo.test.ts` tests `foo.ts`). One workerd per test process, started on first use; state
// (User Store, computed values) persists across invokes until `reset()`.
import { statSync } from "node:fs";
import { resolve } from "node:path";
import { loadProject, seedWorld } from "@ket/cli";
import {
  type ConnectorMock,
  type FetchCall,
  type FetchMock,
  fixtures as fx,
  hooks,
  LocalRuntime,
  type Model,
  type OpMock,
  type Result,
} from "@ket/cli/local";

export type { Result } from "@ket/cli/local";
export { expect, matches } from "./expect.ts";

type Obj = Record<string, unknown>;

export interface InvokeOptions {
  /** path of the script entry (default: configure().script, then KET_SCRIPT) */
  script?: string;
  /** secrets by name for this call (merged over .env.local and configure()) */
  secrets?: Record<string, string>;
  config?: Obj;
  models?: Model[];
  clients?: string[];
  flags?: Obj;
  /** fetch mocks for this call only, checked before the registered ones */
  fetch?: FetchMock[];
  connectors?: Record<string, ConnectorMock>;
  /** any other bridge op: op name → result, or a function of its args */
  ops?: Record<string, OpMock>;
  /** writes become would-do entries instead of changing the mock state */
  dryRun?: boolean;
  deadlineMs?: number;
  env?: { id?: string; slug?: string; kind?: string };
}

interface Settings extends Omit<InvokeOptions, "fetch" | "dryRun" | "deadlineMs"> {
  /** project root holding ket.config (default: KET_PROJECT_ROOT, then the cwd) */
  root?: string;
  /** unmocked fetches go to the network (default false: they fail) */
  passthrough?: boolean;
}

let settings: Settings = {};
// the runtime once started, for the sync reads of `kv`
let current: LocalRuntime | undefined;
const allFetches: FetchCall[] = [];
let rt: Promise<LocalRuntime> | undefined;
let base:
  | { secrets: Record<string, string>; config: Obj; models: Model[]; clients: string[]; flags: Obj }
  | undefined;
const loaded = new Map<string, { name: string; mtime: number }>();
const fetchMocks: FetchMock[] = [];
const connectors: Record<string, ConnectorMock> = {};
const ops: Record<string, OpMock> = {};

/** Defaults for every invoke of this test file. */
export function configure(s: Settings) {
  settings = { ...settings, ...s };
}

/** The shared local runtime (started on first use). */
export function runtime(): Promise<LocalRuntime> {
  rt ??= (async () => {
    const r = await LocalRuntime.start();
    seedWorld(r, await loadProject(settings.root ?? process.env.KET_PROJECT_ROOT ?? process.cwd()));
    const w = r.world;
    current = r;
    base = {
      secrets: { ...w.secrets },
      config: { ...w.config },
      models: [...w.models],
      clients: [...w.clients],
      flags: { ...w.flags },
    };
    return r;
  })();
  return rt;
}

/** Stops the runtime (a later invoke starts a new one). Test processes may also just exit. */
export async function stop() {
  const r = rt;
  rt = undefined;
  loaded.clear();
  current = undefined;
  if (r) await (await r).stop();
}

/** Clears the mock state: User Store, computed values, idempotency keys, users, fetch/connector/op mocks. */
export async function reset() {
  fetchMocks.length = 0;
  allFetches.length = 0;
  for (const k of Object.keys(connectors)) delete connectors[k];
  for (const k of Object.keys(ops)) delete ops[k];
  if (!rt) return;
  const w = (await rt).world;
  w.kv.clear();
  w.computed.clear();
  w.idem.clear();
  w.users = {};
}

async function scriptName(r: LocalRuntime, path: string): Promise<string> {
  const abs = resolve(path);
  const mtime = statSync(abs).mtimeMs;
  const cur = loaded.get(abs);
  if (cur && cur.mtime === mtime) return cur.name;
  const name = `t${loaded.size}${abs
    .replace(/^.*[\\/]/, "")
    .replace(/\.[^.]+$/, "")
    .replace(/[^A-Za-z0-9]/g, "")}`;
  await r.load(name, abs);
  loaded.set(abs, { name, mtime });
  return name;
}

/**
 * Invokes `hook` (`crash.report`, `events.trigger:signup`, `ai.onRequest.initialPickModel`, ….background) of the
 * script with the ctx snapshot `ctx` (see `fixtures`). Resolves to `{status, result, effects, logs, error?, fetches,
 * triggered, would_do, ops}`; an exception in the handler is `status: "error"`, not a rejection.
 */
export async function invoke(
  hook: string,
  ctx: Obj = fx.forHook(hook, hooks().families),
  o: InvokeOptions = {},
): Promise<Result> {
  const path = o.script ?? settings.script ?? process.env.KET_SCRIPT;
  if (!path)
    throw new Error(
      "@ket/script-test: which script? pass { script }, call configure({ script }) or set KET_SCRIPT",
    );
  const r = await runtime();
  const name = await scriptName(r, path);
  const w = r.world;
  const b = base as NonNullable<typeof base>;
  w.secrets = { ...b.secrets, ...settings.secrets, ...o.secrets };
  w.config = { ...b.config, ...settings.config, ...o.config };
  w.models = o.models ?? settings.models ?? b.models;
  w.clients = o.clients ?? settings.clients ?? b.clients;
  w.flags = { ...b.flags, ...settings.flags, ...o.flags };
  w.fetchMocks = [...(o.fetch ?? []), ...fetchMocks];
  w.connectors = { ...settings.connectors, ...connectors, ...o.connectors };
  w.ops = { ...settings.ops, ...ops, ...o.ops };
  w.passthrough = settings.passthrough ?? false;
  w.dryRun = o.dryRun ?? false;
  const res = await r.invoke(hook, ctx, {
    script: name,
    deadlineMs: o.deadlineMs,
    env: o.env ?? settings.env,
  });
  allFetches.push(...res.fetches);
  return res;
}

/** Registers fetch mocks (`url` or `prefix*` → response) for later invokes; `calls` collects what matched. */
export function mockFetch(routes: Record<string, Omit<FetchMock, "url">> | FetchMock[]) {
  const list: FetchMock[] = Array.isArray(routes)
    ? routes
    : Object.entries(routes).map(([url, m]) => ({ url, ...m }));
  fetchMocks.unshift(...list);
  const matches = (c: FetchCall) =>
    list.some(
      (m) =>
        (m.method === undefined || m.method.toUpperCase() === c.method) &&
        (m.url.endsWith("*") ? c.url.startsWith(m.url.slice(0, -1)) : m.url === c.url),
    );
  return {
    /** every fetch of later invokes that one of these routes answered */
    get calls(): FetchCall[] {
      return allFetches.filter(matches);
    },
  };
}

/** A connector mock for `utils.app.db(name)`: `kind_op` (`get`, `sql.query`, `collection.find`, …) → result or fn(payload). */
export function mockConnector(name: string, handlers: ConnectorMock) {
  connectors[name] = handlers;
}

/** A mock for any other bridge op (`users.get`, `flags.evaluate`, `ai.complete`, …). */
export function mockOp(op: string, answer: OpMock) {
  ops[op] = answer;
}

/** The User Store of the local runtime: seed and read values per user (`usr_…` id, or `app:<appId>`). */
export const kv = {
  /** sync write; the runtime must be running (after `await mockKv()` or an invoke) */
  set(user: string, key: string, value: unknown) {
    if (!current) throw new Error("kv.set: no runtime yet; use await mockKv({...}) first");
    const m = current.world.kvOf(user);
    m.set(key, { v: value, ver: (m.get(key)?.ver ?? 0) + 1 });
  },
  /** sync read of the current value (after an awaited invoke) */
  get(user: string, key: string): unknown {
    return current?.world.kvOf(user).get(key)?.v;
  },
  all(user: string): Obj {
    return Object.fromEntries(
      [...(current?.world.kvOf(user) ?? new Map()).entries()].map(([k, c]) => [k, c.v]),
    );
  },
};

/** Seeds User Store values before invoking: `{ [user]: { key: value } }`. */
export async function mockKv(values: Record<string, Obj> = {}) {
  const r = await runtime();
  for (const [user, kvs] of Object.entries(values)) {
    const m = r.world.kvOf(user);
    for (const [k, v] of Object.entries(kvs)) m.set(k, { v, ver: (m.get(k)?.ver ?? 0) + 1 });
  }
  return kv;
}

/** ctx fixtures per hook family; each takes deep-merged overrides. `fixtures.for(hook)` picks by the hook's ctx type. */
export const fixtures = {
  ...fx,
  for: (hook: string, over: Obj = {}) => fx.forHook(hook, hooks().families, over),
};
