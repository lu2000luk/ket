// The script API over the bridge (03 §7, §5.4): per-user handles, ctx construction and the global objects.
// Anything that needs a later issue (net.fetch #48, connectors #55, flags #63, ...) still maps to its bridge op;
// the Elixir side answers `unavailable` until that issue lands.
import { createHash } from "node:crypto";
import { bucket, murmur3 } from "@ket/flags-core";
import {
  addOptions,
  cur,
  curOrNull,
  defs,
  type Effect,
  type Inv,
  type Json,
  KetError,
  register,
  registry,
  schedules as schedulesList,
  slot,
  type TraceAttrs,
} from "./core.ts";

type Obj = Record<string, unknown>;

// ───────── users, KV, flags, offers ─────────
/** A user is passed to the bridge by Ket id, or `{app_id}` when only the customer's id is known. */
export function uref(u: unknown): unknown {
  if (typeof u === "string") return u;
  const o = (u ?? {}) as { id?: string; appId?: string };
  if (o.id) return o.id;
  if (o.appId) return { app_id: o.appId };
  throw new KetError("invalid_input", "expected a user (usr_… id or appId)");
}

interface Cell {
  v: unknown;
  ver: number;
}

function kvApi(inv: Inv, user: unknown) {
  const read = async (keys: string[]) =>
    ((await inv.call<{ values: Record<string, Cell> }>("user.kv.get", { user, keys })).values ??
      {}) as Record<string, Cell>;
  const cas = (key: string, value: unknown, extra: Obj) =>
    inv.call<{ ok: boolean; ver?: number }>("user.kv.cas", {
      user,
      key,
      value,
      idem: inv.nextIdem(),
      ...extra,
    });
  return {
    async get(key: string) {
      return (await read([key]))[key]?.v;
    },
    async getMany(keys: string[]) {
      const values = await read([...keys]);
      return Object.fromEntries(Object.entries(values).map(([k, c]) => [k, c.v]));
    },
    async set(key: string, value: unknown, opts?: { ttlMs?: number }) {
      const ttl_ms = opts?.ttlMs;
      if (typeof value !== "function") {
        await cas(key, value, { ttl_ms }); // no expect_ver: unconditional write
        return value;
      }
      for (let i = 0; i < 5; i++) {
        const cell = (await read([key]))[key];
        const next = (value as (o: unknown) => unknown)(cell?.v);
        if ((await cas(key, next, { expect_ver: cell?.ver ?? null, ttl_ms })).ok) return next;
      }
      throw new KetError("conflict", `kv.set("${key}"): compare-and-set kept losing`);
    },
    async incr(key: string, by = 1) {
      return (
        await inv.call<{ value: number }>("user.kv.incr", { user, key, by, idem: inv.nextIdem() })
      ).value;
    },
    async delete(key: string) {
      await cas(key, null, {});
    },
  };
}

function flagsApi(inv: Inv, user: unknown) {
  const override = (key: string, variant: string | null, ttlMs?: number) =>
    inv.call("flags.override", { key, user, variant, ttl_ms: ttlMs }).then(() => undefined);
  return {
    // the stored override in the reserved "$flags." namespace, read with flags:read (not kv:read)
    async get(key: string) {
      const r = await inv.call<{ override?: unknown }>("flags.get_override", { key, user });
      return r.override ?? null;
    },
    set: (key: string, variant: string, opts?: { ttlMs?: number }) =>
      override(key, variant, opts?.ttlMs),
    clear: (key: string) => override(key, null),
    evaluate: (key: string) => inv.call("flags.evaluate", { key, user }),
  };
}

function offersApi(inv: Inv, user: unknown) {
  return {
    active: () => inv.call<unknown[]>("offers.active", { user }),
    async grant(key: string, opts: { value: unknown; ttlMs?: number; replace?: boolean }) {
      return (
        await inv.call<{ status: string }>("offers.grant", {
          user,
          key,
          value: opts.value,
          ttl_ms: opts.ttlMs,
          replace: opts.replace,
          idem: inv.nextIdem(),
        })
      ).status;
    },
    revoke: (key: string) => inv.call("offers.revoke", { user, key }).then(() => undefined),
  };
}

/** User snapshot (from ctx or `users.get`) plus the handles bound to the invocation. */
export function makeUser(inv: Inv, snap: Obj): Obj {
  const user = uref(snap);
  return {
    counts: {},
    spending: {},
    ...snap,
    kv: kvApi(inv, user),
    flags: flagsApi(inv, user),
    offers: offersApi(inv, user),
    inCohort: async (cohort: string) =>
      (await inv.call<{ member: boolean }>("users.in_cohort", { user, cohort })).member,
    eventCount: async (name: string, opts?: { sinceMs?: number }) =>
      (
        await inv.call<{ count: number }>("users.event_count", {
          user,
          name,
          since_ms: opts?.sinceMs,
        })
      ).count,
    setProps: (set: Obj, opts?: { once?: boolean }) =>
      inv
        .call("users.set_props", opts?.once ? { user, set_once: set } : { user, set })
        .then(() => undefined),
    unsetProps: (keys: string[]) =>
      inv.call("users.set_props", { user, unset: [...keys] }).then(() => undefined),
  };
}

// ───────── effects installed on ctx by hook family (03 §6.2) ─────────
type Fx = Record<string, (...a: never[]) => Effect>;
// a ModelRef's id is its late-bound "$$ket:alias=<alias>" placeholder (R-27): the AI proxy resolves it at use time
const modelId = (m: unknown): unknown =>
  typeof m === "string" ? m : ((m as Obj).id ?? (m as Obj).alias);
// R-29 (04 §16.1): a full OpenAI body through the AI proxy; the answer is the OpenAI object plus `ket` meta
const inference = (
  inv: Inv,
  kind: "chat" | "embeddings",
  model: unknown,
  body: Obj,
  opts?: { timeoutMs?: number },
) => inv.call("ai.inference", { kind, model: modelId(model), body, timeout_ms: opts?.timeoutMs });
// smartDecide picks among alias names
const aliasName = (m: unknown): unknown =>
  typeof m === "string" ? m : ((m as Obj).alias ?? (m as Obj).id);
const crashFx = {
  setPriority: (v: number) => ({ t: "crash.set_priority", v }),
  addTags: (tags: Obj) => ({ t: "crash.add_tags", tags }),
  assign: (member: string) => ({ t: "crash.assign", member }),
  ignore: (o?: { untilMs?: number }) => ({ t: "crash.ignore", until_ms: o?.untilMs }),
  skipAlerts: () => ({ t: "crash.skip_alerts" }),
};
const FX: [RegExp, Fx][] = [
  [/^crash\./, crashFx as unknown as Fx],
  [
    /^crash\.beforeGroup/,
    {
      setFingerprint: (parts: string[]) => ({ t: "crash.set_fingerprint", parts }),
    } as unknown as Fx,
  ],
  [
    /^feedback\.submitted/,
    {
      setCategory: (v: string) => ({ t: "feedback.set_category", v }),
      addTags: (tags: string[]) => ({ t: "feedback.add_tags", tags }),
      setSentiment: (v: string) => ({ t: "feedback.set_sentiment", v }),
    } as unknown as Fx,
  ],
  [
    /^ai\./,
    {
      setParams: (params: Obj) => ({ t: "ai.set_params", params }),
      tag: (key: string, value: string) => ({ t: "ai.tag", key, value }),
      logMode: (mode: string) => ({ t: "ai.set_log_mode", mode }),
      setAbortBehavior: (v: string) => ({ t: "ai.set_abort_behavior", v }),
    } as unknown as Fx,
  ],
  [
    /^ai\.onRequest\.beforeSend/,
    {
      setMessages: (messages: unknown[]) => ({ t: "ai.set_messages", messages }),
      addFallback: (m: unknown) => ({ t: "ai.add_fallback", model: modelId(m) }),
      block: (o: Obj) => ({ t: "ai.block", ...o }),
    } as unknown as Fx,
  ],
  [
    /^journeys\.node/,
    {
      setVar: (key: string, value: unknown) => ({ t: "journeys.set_var", key, value }),
    } as unknown as Fx,
  ],
  [
    /^messaging\.beforeSend/,
    {
      cancel: (reason: string) => ({ t: "messaging.cancel", reason }),
      setVar: (key: string, value: unknown) => ({ t: "messaging.set_var", key, value }),
    } as unknown as Fx,
  ],
];
const CONVERSATION_FX: Fx = {
  setModel: (m: unknown) => ({ t: "ai.conversation.set_model", model: modelId(m) }),
  setModelReasoningEffort: (v: unknown) => ({ t: "ai.conversation.set_model_reasoning_effort", v }),
  setMetadata: (key: string, value: string) => ({ t: "ai.conversation.set_metadata", key, value }),
  clearOverrides: () => ({ t: "ai.conversation.clear_overrides" }),
} as unknown as Fx;

function bind(inv: Inv, target: Obj, fx: Fx): void {
  for (const [name, mk] of Object.entries(fx)) {
    target[name] = (...a: never[]) => inv.effect(mk(...a));
  }
}

// ───────── config, models, clients ─────────
export interface Cfg {
  v: number;
  vars: Obj;
  models: Obj[];
  clients: string[];
}
const cfgCache = new Map<string, Cfg>(); // (env, v) → config; cleared with the isolate
export async function resolveConfig(inv: Inv, env: string, ref: Obj | undefined): Promise<Cfg> {
  const v = ref?.v as number;
  const k = `${env}:${v}`;
  let cfg = ref && "vars" in ref ? (ref as unknown as Cfg) : cfgCache.get(k);
  cfg ??= await inv.call<Cfg>("config.get", { v }); // ref miss: the isolate was re-created
  cfgCache.delete(k);
  cfgCache.set(k, cfg);
  if (cfgCache.size > 16) cfgCache.delete(cfgCache.keys().next().value as string);
  return cfg;
}

function modelRegistry(models: Obj[]) {
  const by = new Map(models.map((m) => [String(m.alias ?? m.id), m]));
  const reg = (alias: string) => {
    const m = by.get(alias);
    if (!m) throw new KetError("unknown_model", `unknown model alias "${alias}"`);
    return m;
  };
  const list = () => [...models];
  reg.list = list;
  reg.has = (alias: string) => by.has(alias);
  reg.forDeciding = (f: { aliases?: string[]; tags?: string[]; requires?: string[] } = {}) => {
    const sel = models.filter(
      (m) =>
        m.usageDescription &&
        (!f.aliases || f.aliases.includes(m.alias as string)) &&
        [...(f.tags ?? []), ...(f.requires ?? [])].every((t) => (m.tags as string[]).includes(t)),
    );
    return {
      models: sel,
      format: () => sel.map((m) => `- ${m.alias}: ${m.usageDescription}`).join("\n"),
    };
  };
  return reg;
}

function clientRegistry(slugs: string[]) {
  const reg = (slug: string) => {
    if (!slugs.includes(slug)) throw new KetError("unknown_client", `unknown client "${slug}"`);
    return slug;
  };
  reg.list = () => [...slugs];
  return reg;
}

// ───────── ctx ─────────
export interface Call {
  hook: string;
  inv: string;
  deadline: number;
  key?: string;
  requestId?: string;
  /** Stable across retries (03 §16), from the `ket-idempotency-key` invoke header. */
  idempotencyKey?: string;
  env?: string;
  ctx?: Obj;
  config?: Obj;
}

export async function buildCtx(inv: Inv, call: Call): Promise<Obj> {
  const snap = call.ctx ?? {};
  const cfg = await resolveConfig(inv, call.env ?? "", call.config);
  const inSnap = (snap.invocation ?? {}) as Obj;
  inv.idempotencyKey = (inSnap.idempotencyKey as string) ?? call.idempotencyKey ?? inv.id;
  inv.hook = call.hook;
  inv.timezone = ((snap.project as Obj | undefined)?.timezone as string) ?? "UTC";
  const lastUser = (snap.request as Obj | undefined)?.lastUserMessage;
  inv.decideInput = typeof lastUser === "string" ? lastUser : undefined;
  // AI request ctxs carry the env's aliases as ModelRefs (04 §7.3); the config snapshot's list is the fallback
  const models = (Array.isArray(snap.models) ? snap.models : cfg.models) as Obj[];
  const ctx: Obj = {
    ...snap,
    invocation: {
      id: inv.id,
      hook: call.hook,
      attempt: 1,
      idempotencyKey: inv.idempotencyKey,
      deadlineAt: call.deadline,
      scriptVersion: call.key?.split(":")[0] ?? "",
      deployment: null,
      depth: 0,
      dryRun: false,
      ...inSnap,
    },
    config: cfg.vars,
    models: modelRegistry(models),
    clients: clientRegistry(cfg.clients),
    data: snap.data ?? {},
    user: snap.user ? makeUser(inv, snap.user as Obj) : null,
    log: Object.fromEntries(
      ["debug", "info", "warn", "error"].map((l) => [
        l,
        (msg: string, attrs?: unknown) => inv.log(l, msg, attrs),
      ]),
    ),
    waitUntil: (p: Promise<unknown>) => inv.track(p),
    textModelInference: (model: unknown, request: Obj, opts?: { timeoutMs?: number }) =>
      inference(inv, "chat", model, request, opts),
    embeddingModelInference: (model: unknown, request: Obj, opts?: { timeoutMs?: number }) =>
      inference(inv, "embeddings", model, request, opts),
    toJSON: () => snap,
  };
  // ModelRefs are interned per invocation (03 §7), so `ctx.requestedModel === ctx.models("default")` holds (03 §8 ex. 1)
  const reg = ctx.models as ReturnType<typeof modelRegistry>;
  const intern = (m: unknown) => {
    const a = (m as Obj | null)?.alias;
    return typeof a === "string" && reg.has(a) ? reg(a) : m;
  };
  for (const k of ["requestedModel", "model"]) if (ctx[k]) ctx[k] = intern(ctx[k]);
  if (ctx.conversation)
    ctx.conversation = {
      ...(ctx.conversation as Obj),
      model: intern((ctx.conversation as Obj).model) ?? null,
    };
  const id = call.hook.replace(/:.*$/, "");
  for (const [re, fx] of FX) if (re.test(id)) bind(inv, ctx, fx);
  if (ctx.conversation) bind(inv, ctx.conversation as Obj, CONVERSATION_FX);
  if (ctx.request && (ctx.request as Obj).url && id.startsWith("http.route")) {
    const r = ctx.request as {
      method: string;
      url: string;
      headers?: Record<string, string>;
      body?: string;
      body_base64?: string;
    };
    // a non-UTF-8 body arrives base64; GET and HEAD requests cannot carry one
    const body = r.body_base64 !== undefined ? unb64(r.body_base64) : r.body;
    const bodied = r.method !== "GET" && r.method !== "HEAD" && body !== undefined;
    ctx.request = new Request(r.url, {
      method: r.method,
      headers: r.headers,
      body: bodied ? body : undefined,
    });
    ctx.query = new URL(r.url).searchParams;
  }
  if (ctx.webhook && id.startsWith("webhooks.receive")) {
    const w = ctx.webhook as Obj;
    ctx.webhook = { ...w, json: () => JSON.parse(w.body as string) };
  }
  return ctx;
}

const TEXT = /^(text\/|application\/(json|xml|javascript|x-www-form-urlencoded)|[^;]*\+(json|xml))/;

/** Handler results must be JSON; a Response from `http.route` becomes `{status, headers, body | body_base64}`
 *  (base64 for a content type that is not text, so binary bodies survive the JSON wire). Any other non-null
 *  `http.route` result is a JsonValue (03 §6.2) and becomes a 200 JSON (or text, for a string) body. */
export async function toResult(r: unknown, hook = ""): Promise<unknown> {
  if (r === undefined) return null;
  if (hook.startsWith("http.route:") && r !== null && !(r instanceof Response))
    return { status: 200, body: r };
  if (r instanceof Response) {
    const status = r.status;
    const headers = Object.fromEntries(r.headers);
    const type = r.headers.get("content-type") ?? "";
    if (type === "" || TEXT.test(type)) return { status, headers, body: await r.text() };
    return { status, headers, body_base64: b64(new Uint8Array(await r.arrayBuffer())) };
  }
  return r;
}

// ───────── bytes ─────────
const enc = new TextEncoder();
const b64 = (b: Uint8Array): string => Buffer.from(b).toString("base64");
const unb64 = (s: string): Uint8Array<ArrayBuffer> => new Uint8Array(Buffer.from(s, "base64"));
type Body = string | ArrayBuffer | Uint8Array;
const bytes = (b: Body): Uint8Array =>
  typeof b === "string" ? enc.encode(b) : new Uint8Array(b as ArrayBuffer);

// ───────── utils ─────────
interface FetchInit {
  method?: string;
  headers?: Record<string, string>;
  body?: Body;
  json?: Json;
  timeoutMs?: number;
  maxBytes?: number;
  redirect?: "follow" | "manual" | "error";
  sign?: { secret: string; id?: string };
}

async function netFetch(url: string, init: FetchInit = {}): Promise<Response> {
  const headers = { ...init.headers };
  let body = init.body;
  if (init.json !== undefined) {
    body = JSON.stringify(init.json);
    headers["content-type"] ??= "application/json";
  }
  const inv = cur();
  const r = await inv.call<{
    status: number;
    headers?: Record<string, string>;
    body_b64?: string;
  }>("net.fetch", {
    url_ref: url,
    seq: inv.nextFetchSeq(),
    method: init.method ?? (body === undefined ? "GET" : "POST"),
    headers,
    body_b64: body === undefined ? undefined : b64(bytes(body)),
    timeout_ms: init.timeoutMs,
    max_bytes: init.maxBytes,
    redirect: init.redirect,
    sign: init.sign ? { secret: init.sign.secret, id: init.sign.id } : undefined,
  });
  const data = r.body_b64 ? unb64(r.body_b64) : null;
  return new Response(r.status === 204 || r.status === 304 ? null : data, {
    status: r.status,
    headers: r.headers,
  });
}

async function hook2result(p: Promise<Response>) {
  const res = await p;
  return { ok: res.ok, status: res.status, body: await res.text() };
}

function discord(url: string, m: Obj) {
  const payload = {
    content: m.content,
    username: m.username,
    avatar_url: m.avatarUrl,
    embeds: m.embeds,
    allowed_mentions: m.allowedMentions,
  };
  if (typeof m.content === "string" && m.content.length > 2000) {
    throw new KetError("invalid_input", "discord content is over 2000 characters");
  }
  const target = m.threadId ? `${url}${url.includes("?") ? "&" : "?"}thread_id=${m.threadId}` : url;
  const files = (m.files ?? []) as { name: string; contentType: string; data: Uint8Array }[];
  if (!files.length)
    return hook2result(netFetch(target, { method: "POST", json: payload as Json }));
  const fd = new FormData();
  fd.set("payload_json", JSON.stringify(payload));
  files.forEach((f, i) => {
    fd.set(`files[${i}]`, new Blob([f.data as BlobPart], { type: f.contentType }), f.name);
  });
  const mp = new Response(fd); // serializes the multipart body and picks the boundary
  return mp.arrayBuffer().then((body) =>
    hook2result(
      netFetch(target, {
        method: "POST",
        headers: { "content-type": mp.headers.get("content-type") as string },
        body,
      }),
    ),
  );
}

async function slack(url: string, m: Obj) {
  const files = (m.attachments ?? []) as { name: string; contentType: string; data: Uint8Array }[];
  if (!files.length) {
    return hook2result(
      netFetch(url, {
        method: "POST",
        json: { text: m.text, blocks: m.blocks, thread_ts: m.threadTs } as Json,
      }),
    );
  }
  if (!m.botToken || !m.channel)
    throw new KetError("invalid_input", "slack attachments need botToken and channel");
  const auth = { authorization: `Bearer ${m.botToken}` };
  const api = (method: string, init: FetchInit) =>
    netFetch(`https://slack.com/api/${method}`, { method: "POST", ...init });
  const uploaded: { id: string; title: string }[] = [];
  for (const f of files) {
    const q = new URLSearchParams({ filename: f.name, length: String(f.data.byteLength) });
    const up = (await (
      await api("files.getUploadURLExternal", {
        headers: { ...auth, "content-type": "application/x-www-form-urlencoded" },
        body: q.toString(),
      })
    ).json()) as { ok: boolean; upload_url: string; file_id: string };
    if (!up.ok) throw new KetError("upstream_error", "slack files.getUploadURLExternal failed");
    await netFetch(up.upload_url, {
      method: "POST",
      headers: { "content-type": f.contentType },
      body: f.data,
    });
    uploaded.push({ id: up.file_id, title: f.name });
  }
  return hook2result(
    api("files.completeUploadExternal", {
      headers: auth,
      json: {
        files: uploaded,
        channel_id: m.channel,
        initial_comment: m.text,
        thread_ts: m.threadTs,
      } as unknown as Json,
    }),
  );
}

async function verifyHmac(o: {
  secret: string;
  payload: string;
  scheme?: string;
  headers?: Record<string, string>;
  signature?: string;
  algo?: string;
  encoding?: string;
}): Promise<boolean> {
  const secret = await secretsApi.get(o.secret);
  const std = (o.scheme ?? "raw") === "standard-webhooks";
  const key = await crypto.subtle.importKey(
    "raw",
    std && secret.startsWith("whsec_") ? unb64(secret.slice(6)) : enc.encode(secret),
    { name: "HMAC", hash: o.algo === "sha1" ? "SHA-1" : "SHA-256" },
    false,
    ["sign"],
  );
  const mac = async (s: string) =>
    new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(s)));
  const same = (a: string, b: string) =>
    a.length === b.length &&
    [...a].reduce((d, c, i) => d | (c.charCodeAt(0) ^ b.charCodeAt(i)), 0) === 0;
  if (!std) {
    const m = await mac(o.payload);
    const want = o.encoding === "base64" ? b64(m) : Buffer.from(m).toString("hex");
    return same(want, o.signature ?? "");
  }
  const h = Object.fromEntries(
    Object.entries(o.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v]),
  );
  const id = h["webhook-id"];
  const ts = h["webhook-timestamp"];
  if (!id || !ts || !h["webhook-signature"]) return false;
  if (Math.abs(Date.now() / 1000 - Number(ts)) > 300) return false;
  const want = b64(await mac(`${id}.${ts}.${o.payload}`));
  return h["webhook-signature"]
    .split(" ")
    .some((s) => s.startsWith("v1,") && same(s.slice(3), want));
}

const startOfToday = (tz: string, now = Date.now()): number => {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone: tz,
    hourCycle: "h23",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  }).formatToParts(now);
  const p = Object.fromEntries(parts.map((x) => [x.type, Number(x.value)]));
  // shortcut: a DST change inside the current day moves this by an hour; use a tz library if that ever matters
  return now - (((p.hour * 60 + p.minute) * 60 + p.second) * 1000 + (now % 1000));
};

function appDb(name: string) {
  const q = (
    kind_op: string,
    payload: Obj,
    o: { timeoutMs?: number; maxRows?: number; cacheTtlMs?: number } = {},
  ) =>
    cur().call("appdb.query", {
      connector: name,
      kind_op,
      payload,
      timeout_ms: o.timeoutMs,
      max_rows: o.maxRows,
      cache_ttl_ms: o.cacheTtlMs,
    });
  const collection = (c: string) =>
    new Proxy(
      {},
      {
        get:
          (_t, m: string) =>
          (...args: unknown[]) =>
            q(`collection.${m}`, { collection: c, args }),
      },
    );
  // sql: query(sql, params, opts); everything else (redis commands, http verbs) is `kind_op = method name`
  return new Proxy(
    {},
    {
      get: (_t, m: string) =>
        m === "collection"
          ? collection
          : m === "query"
            ? (sql: string, params: unknown[] = [], o?: Obj) => q("sql.query", { sql, params }, o)
            : (...args: unknown[]) => q(m, { args }).then(httpResult),
    },
  );
}

/** An http connector reply {status, headers, body, truncated} gains json()/text() (HttpResult); other replies pass. */
function httpResult(r: unknown): unknown {
  if (r === null || typeof r !== "object") return r;
  const o = r as Obj;
  if (typeof o.status !== "number" || typeof o.headers !== "object" || !("body" in o)) return r;
  const body = o.body;
  const text = () =>
    typeof body === "string"
      ? body
      : Buffer.from(String((body as Obj | null)?.$base64 ?? ""), "base64").toString("utf8");
  return { ...o, text, json: () => JSON.parse(text()) };
}

// ───────── utils.scratchpad (03 §22): page context of a scratch run ─────────
function scratchOf(inv: Inv): NonNullable<Inv["scratch"]> {
  if (!inv.scratch)
    throw new KetError(
      "forbidden_capability",
      "utils.scratchpad is only available in a scratch run",
      {
        reason: "not_scratch",
      },
    );
  return inv.scratch;
}
/** The entity through its read Op, with the caller's permissions (bridge op `scratchpad.load`). */
const loader = (kind: string) => (id: string) => {
  const inv = cur();
  scratchOf(inv);
  return inv.call("scratchpad.load", { kind, id });
};
export const scratchpad = {
  async current(): Promise<{ kind: string; id: string; data: unknown } | null> {
    const inv = cur();
    const c = scratchOf(inv).context;
    if (!c) return null;
    return { kind: c.kind, id: c.id, data: await inv.call("scratchpad.load", c) };
  },
  args: (): unknown => scratchOf(cur()).args,
  user: loader("user"),
  event: loader("event"),
  flag: loader("flag"),
  cohort: loader("cohort"),
  insight: loader("insight"),
  crash: loader("crash"),
  session: loader("session"),
  dataset: loader("dataset"),
};

// ───────── utils.trace (13 §23): the script's own spans inside its invocation's trace ─────────
const MAX_TRACE_ATTRS = 16;
const MAX_TRACE_VALUE = 1024;
function traceAttrs(a?: Record<string, unknown>): TraceAttrs | undefined {
  if (!a || typeof a !== "object") return undefined;
  const out: TraceAttrs = {};
  for (const [k, v] of Object.entries(a).slice(0, MAX_TRACE_ATTRS)) {
    if (typeof v === "string") out[k] = v.slice(0, MAX_TRACE_VALUE);
    else if (typeof v === "number" || typeof v === "boolean") out[k] = v;
  }
  return out;
}
export const trace = {
  /** Times `fn` as a child span of the current hook invocation; outside an invocation it just runs `fn`. */
  async span<T>(
    name: string,
    fn: () => T | Promise<T>,
    attrs?: Record<string, string | number | boolean>,
  ): Promise<T> {
    const inv = curOrNull();
    return inv ? inv.userSpan(String(name), fn, traceAttrs(attrs)) : await fn();
  },
  /** Adds an event (a log point) to the current span. */
  event(name: string, attrs?: Record<string, string | number | boolean>): void {
    curOrNull()?.userEvent(String(name), traceAttrs(attrs));
  },
  /** The request id (`req_…`) when the hook runs on a request, else null. */
  get requestId(): string | null {
    const rid = curOrNull()?.rid;
    return typeof rid === "string" && rid.startsWith("req_") ? rid : null;
  },
};

const duration = (ms: number) => (n: number) => n * ms;
// ───────── utils.adSpend (22 §9.4) ─────────
const snake = (k: string) => k.replace(/[A-Z]/g, (c) => `_${c.toLowerCase()}`);

const snakeKeys = (o: Obj): Obj =>
  Object.fromEntries(Object.entries(o).map(([k, v]) => [snake(k), v]));
const camelKeys = (o: Obj): Obj =>
  Object.fromEntries(
    Object.entries(o).map(([k, v]) => [
      k.replace(/_([a-z])/g, (_, c: string) => c.toUpperCase()),
      v,
    ]),
  );

/** Bridge ops ad_spend.upsert / ad_spend.query / ad_spend.report / ad_spend.diagnose / ad_spend.audit /
 *  ad_spend_sources.get_state|set_state; rows and report options go snake_case. */
const adSpend = {
  upsert: (source: string, rows: readonly Obj[], o: { replaceDates?: boolean } = {}) =>
    cur().call("ad_spend.upsert", {
      source,
      rows: rows.map(snakeKeys),
      replace_dates: o.replaceDates,
    }),
  query: async (q: {
    from: string;
    to: string;
    groupBy?: readonly string[];
    sources?: readonly string[];
  }) =>
    (
      await cur().call<{ rows: Obj[] }>("ad_spend.query", {
        from: q.from,
        to: q.to,
        group_by: q.groupBy,
        sources: q.sources,
      })
    ).rows,
  // goal keys (valueProperty…) go snake_case too; their `columns`/`filters` values stay as given
  report: async (q: Obj) =>
    camelKeys(
      await cur().call<Obj>("ad_spend.report", {
        ...snakeKeys(q),
        ...(Array.isArray(q.goals) ? { goals: (q.goals as Obj[]).map(snakeKeys) } : {}),
      }),
    ),
  diagnose: (q: Obj = {}) => cur().call("ad_spend.diagnose", snakeKeys(q)),
  audit: (q: Obj = {}) => cur().call("ad_spend.audit", snakeKeys(q)),
  state: async (source: string) =>
    (await cur().call<{ state: unknown }>("ad_spend_sources.get_state", { id: source })).state ??
    null,
  setState: async (source: string, value: unknown) => {
    await cur().call("ad_spend_sources.set_state", { id: source, state: value });
  },
};

// ───────── utils.annotations (22 §20) ─────────
const iso = (t: number | null | undefined) =>
  t === undefined ? undefined : t === null ? null : new Date(t).toISOString();
const epoch = (t: unknown) => (typeof t === "string" ? Date.parse(t) : null);
const annotation = (a: Obj) => ({
  id: a.id,
  text: a.text,
  at: epoch(a.starts_at),
  endAt: epoch(a.ends_at),
  kind: a.kind,
  scope: a.scope,
  scopeId: a.scope_id ?? null,
  env: a.env_id ?? null,
  tags: a.tags ?? [],
});

/** Bridge ops annotations.create / list / update / delete; times are epoch ms here, ISO to the Op. */
const annotations = {
  create: async (a: {
    text: string;
    at?: number;
    endAt?: number;
    scope?: string;
    scopeId?: string;
    env?: string | null;
    tags?: readonly string[];
  }) =>
    annotation(
      await cur().call<Obj>("annotations.create", {
        text: a.text,
        starts_at: iso(a.at),
        ends_at: iso(a.endAt),
        scope: a.scope,
        scope_id: a.scopeId,
        ...(a.env === undefined ? {} : { env_id: a.env }),
        tags: a.tags,
      }),
    ),
  list: async (
    q: {
      from?: number;
      to?: number;
      kinds?: readonly string[];
      scope?: string;
      scopeId?: string;
      tags?: readonly string[];
    } = {},
  ) =>
    (
      await cur().call<{ annotations: Obj[] }>("annotations.list", {
        from: iso(q.from),
        to: iso(q.to),
        kinds: q.kinds,
        scope: q.scope,
        scope_id: q.scopeId,
        tags: q.tags,
      })
    ).annotations.map(annotation),
  update: async (
    id: string,
    p: { text?: string; at?: number; endAt?: number | null; tags?: readonly string[] },
  ) =>
    annotation(
      await cur().call<Obj>("annotations.update", {
        id,
        text: p.text,
        starts_at: iso(p.at),
        ...(p.endAt === undefined ? {} : { ends_at: iso(p.endAt) }),
        tags: p.tags,
      }),
    ),
  delete: async (id: string) => {
    await cur().call("annotations.delete", { id });
  },
};

// ───────── utils.metrics (26 §15.2) ─────────

type KrmMonitor = {
  id: string;
  name: string;
  state: string;
  last_seen_at?: string | null;
  agent_version?: string | null;
  os?: string | null;
  arch?: string | null;
  labels?: Record<string, string>;
};
const monitor = (m: KrmMonitor) => ({
  id: m.id,
  name: m.name,
  state: m.state,
  lastSeenAt: epoch(m.last_seen_at),
  version: m.agent_version ?? null,
  os: m.os ?? null,
  arch: m.arch ?? null,
  labels: m.labels ?? {},
});

type MetricsQ = {
  metric: string;
  monitors?: readonly string[];
  labels?: Record<string, string>;
  aggregation?: string;
  groupBy?: readonly string[];
  since?: number;
  until?: number;
  stepMs?: number;
};

/** Bridge ops krm_metrics.query / krm_metrics.latest / obs.promql / krm_monitors.list|get (capability metrics: "read"). */
const metrics = {
  query: async (q: MetricsQ) => {
    const r = await cur().call<{
      series: {
        monitor: string | null;
        labels: Record<string, string>;
        points: [number, number | null][];
      }[];
    }>("krm_metrics.query", {
      metric: q.metric,
      monitors: q.monitors,
      labels: q.labels,
      aggregation: q.aggregation,
      group_by: q.groupBy,
      from: iso(q.since),
      to: iso(q.until),
      step_s: q.stepMs === undefined ? undefined : Math.max(1, Math.round(q.stepMs / 1000)),
    });
    // gaps (null buckets) are left out of points
    return r.series.map((s) => ({
      metric: q.metric,
      monitor: s.monitor ?? "",
      labels: s.labels,
      points: s.points.filter((p) => p[1] !== null).map(([ts, value]) => ({ ts, value })),
    }));
  },
  latest: async (q: Omit<MetricsQ, "since" | "until" | "stepMs">) =>
    (
      await cur().call<{
        points: {
          metric: string;
          monitor: string | null;
          labels: Record<string, string>;
          ts: number;
          value: number;
        }[];
      }>("krm_metrics.latest", { metric: q.metric, monitors: q.monitors, labels: q.labels })
    ).points.map((p) => ({
      metric: p.metric,
      monitor: p.monitor ?? "",
      labels: p.labels,
      ts: p.ts,
      value: p.value,
    })),
  promql: (
    query: string,
    o: { at?: number; since?: number; until?: number; stepMs?: number } = {},
  ) =>
    cur().call(
      "obs.promql",
      o.since === undefined
        ? { kind: "query", query, time: iso(o.at) }
        : {
            kind: "query_range",
            query,
            start: iso(o.since),
            end: iso(o.until),
            step_s: o.stepMs === undefined ? undefined : o.stepMs / 1000,
          },
    ),
  monitors: {
    list: async (q: { state?: string; label?: string } = {}) =>
      (
        await cur().call<{ monitors: KrmMonitor[] }>("krm_monitors.list", {
          state: q.state,
          label: q.label,
          limit: 200,
        })
      ).monitors.map(monitor),
    get: async (name: string) => {
      try {
        return monitor(await cur().call<KrmMonitor>("krm_monitors.get", { monitor: name }));
      } catch (e) {
        if ((e as { code?: string }).code === "not_found") return null;
        throw e;
      }
    },
  },
};

// ───────── utils.obs (21 §4.4, §5.3) ─────────

type ObsRange = { start?: number; end?: number; stepMs?: number; limit?: number };
const seconds = (ms: number | undefined) => (ms === undefined ? undefined : ms / 1000);

/** Bridge ops obs.query / obs.sources / obs.promql / obs.logql / obs.traceql (capability obs: "read"). */
const obs = {
  query: (q: {
    shape: string;
    query: Obj;
    sources?: "all" | readonly string[];
    timeoutMs?: number;
  }) => {
    // a slow source is left out of the answer (partial) instead of taking the hook's deadline with it
    const left = cur().deadline - Date.now();
    const wait = Math.min(q.timeoutMs ?? 10_000, left);
    return cur().call("obs.query", {
      shape: q.shape,
      query: q.query,
      sources: q.sources === "all" ? undefined : q.sources,
      timeout_ms: Math.round(Math.min(60_000, Math.max(100, wait))),
    });
  },
  sources: async () => (await cur().call<{ sources: Json[] }>("obs.sources", {})).sources,
  promql: (query: string, o: ObsRange = {}) =>
    cur().call(
      "obs.promql",
      o.start === undefined
        ? { kind: "query", query, time: iso(o.end) }
        : {
            kind: "query_range",
            query,
            start: iso(o.start),
            end: iso(o.end),
            step_s: seconds(o.stepMs),
          },
    ),
  logql: (query: string, o: ObsRange = {}) =>
    cur().call("obs.logql", {
      kind: "query_range",
      query,
      start: iso(o.start),
      end: iso(o.end),
      limit: o.limit,
      step_s: seconds(o.stepMs),
    }),
  // a stepMs asks for a metrics query (rate(), count_over_time(), …), as Tempo's own two endpoints
  traceql: (query: string, o: ObsRange = {}) =>
    cur().call("obs.traceql", {
      kind: o.stepMs === undefined ? "search" : "metrics",
      query,
      start: iso(o.start),
      end: iso(o.end),
      limit: o.limit,
      step_s: seconds(o.stepMs),
    }),
};

// ───────── utils.ket (21 §10) ─────────

type PeerOpts = { timeoutMs?: number; wait?: boolean; env?: string };

/** A user of the peer. Its usr_ ids are not this instance's: an appId names the same person on both. */
function peerRef(u: unknown): unknown {
  const o = (u ?? {}) as { id?: string; appId?: string | null; kv?: unknown };
  if (o.appId) return { app_id: o.appId };
  if (typeof o.kv === "object")
    throw new KetError(
      "invalid_input",
      "this user has no appId, so the other Ket instance cannot know them: identify the user first",
    );
  return uref(u);
}

function appId(u: unknown): string {
  const r = peerRef(u);
  if (typeof r === "string")
    throw new KetError("invalid_input", "expected {appId}: flags are evaluated for an app user id");
  return (r as { app_id: string }).app_id;
}

/**
 * The client of the `ket` integration `peer` (bridge ops ket_peers.info / .op / .sql, capability ketPeers). Its
 * namespaces are the local ones, each method the remote Op behind it; the peer's share allows or refuses the Op.
 */
function connect(peer: string, base: { env?: string } = {}) {
  const run = <T = Json>(op: string, input: Obj, o: PeerOpts & { user?: unknown } = {}) =>
    cur().call<T>("ket_peers.op", {
      peer,
      op,
      input,
      env: o.env ?? base.env,
      user: o.user,
      wait: o.wait,
      timeout_ms: o.timeoutMs,
    });
  const user = (o: { user?: unknown }) => ({ user: o.user ? peerRef(o.user) : undefined });
  return {
    name: peer,
    info: () => cur().call("ket_peers.info", { peer }),
    op: (name: string, input: Obj = {}, o: PeerOpts = {}) => run(name, input, o),
    sql: (query: string, params: Obj = {}, o: PeerOpts & { dialect?: string } = {}) =>
      cur().call("ket_peers.sql", {
        peer,
        query,
        params,
        env: o.env ?? base.env,
        dialect: o.dialect,
        timeout_ms: o.timeoutMs,
      }),
    events: {
      async trigger(name: string, from: Obj = {}) {
        const isCtx = typeof from.toJSON === "function";
        const o = isCtx ? { user: from.user } : from;
        const uuid = crypto.randomUUID();
        const ts = (o.ts as number) ?? Date.now();
        const ref = o.user ? peerRef(o.user) : undefined;
        if (typeof ref === "string")
          throw new KetError("invalid_input", "expected a user with an appId");
        const r = await run<{ rejected?: { code?: string; message?: string }[] }>(
          "events.capture",
          {
            events: [
              {
                event: name,
                uuid,
                ts,
                properties: o.props,
                ...(ref ? { app_user_id: (ref as Obj).app_id } : { anonymous_id: `ket:${uuid}` }),
              },
            ],
            trust_timestamps: true,
          },
        );
        const no = r.rejected?.[0];
        if (no)
          throw new KetError(
            "invalid_input",
            `${peer} refused the event ${name}: ${no.message ?? no.code ?? "rejected"}`,
            no as Obj,
          );
        return { id: `evt_${uuid.replaceAll("-", "")}` };
      },
    },
    users: {
      async get(ref: unknown) {
        try {
          const u = await run<Obj>("users.get", {}, { user: peerRef(ref) });
          return {
            id: u.user_id,
            appId: u.app_user_id ?? null,
            createdAt: epoch(u.first_seen),
            lastSeenAt: epoch(u.last_seen),
            props: u.properties ?? {},
          };
        } catch (e) {
          // only the peer's "user not found": a missing peer or environment is not_found too, and no answer about the user
          const there = e instanceof KetError ? (e.details?.remote_details as Obj) : undefined;
          if (there?.field === "user" && (e as KetError).code === "not_found") return null;
          throw e;
        }
      },
    },
    insights: {
      async run(id: string, o: Obj = {}) {
        return insightTable(
          await run<ExportAnswer>("insights.export", {
            insight_id: id,
            format: "json",
            store: false,
            inline: true,
            ...insightOpts(o),
          }),
        );
      },
    },
    flags: {
      async get(key: string, ref?: unknown) {
        const r = await run<{ flags: Record<string, { value: Json }> }>("flags.evaluate", {
          keys: [key],
          context: ref ? { user: { appId: appId(ref) } } : {},
        });
        return r.flags[key]?.value;
      },
      override: (ref: unknown, key: string, variant: string | null, o: { ttlMs?: number } = {}) =>
        run(
          variant === null ? "flags.clear_user_override" : "flags.set_user_override",
          variant === null ? { key } : { key, variant, ttl_ms: o.ttlMs },
          { user: peerRef(ref) },
        ).then(() => undefined),
    },
    computed: {
      get: async (key: string, o: { user?: unknown } = {}) =>
        (await run<{ value?: unknown }>("computed.get", { key }, user(o))).value ?? undefined,
      set: (
        key: string,
        value: unknown,
        o: { user?: unknown; ttlMs?: number; public?: boolean } = {},
      ) =>
        run("computed.set", { key, value, ttl_ms: o.ttlMs, public: o.public }, user(o)).then(
          () => undefined,
        ),
      delete: (key: string, o: { user?: unknown } = {}) =>
        run("computed.delete", { key }, user(o)).then(() => undefined),
    },
  };
}

// ───────── utils.railway (27 §18.1) ─────────
type Layout = Readonly<Record<string, number>>;

/** Bridge ops railway.status / railway.replicas / railway_edge.http_log / railway_scale.* (capability railway: "read";
 *  scale.apply needs railway: "admin"). */
const railwayUtils = {
  status: () => cur().call("railway.status", {}),
  replicas: (q: { service?: string } = {}) =>
    cur().call("railway.replicas", { service: q.service }),
  edgeLog: async (requestId: string) => {
    try {
      return await cur().call("railway_edge.http_log", { request_id: requestId });
    } catch (e) {
      if ((e as { code?: string }).code === "not_found") return null;
      throw e;
    }
  },
  scale: {
    get: (q: { service?: string } = {}) => cur().call("railway_scale.get", { service: q.service }),
    preview: (layout: Layout, q: { service?: string } = {}) =>
      cur().call("railway_scale.preview", { layout, service: q.service }),
    apply: (layout: Layout, q: { service?: string; reason?: string } = {}) =>
      cur().call("railway_scale.apply", { layout, service: q.service, reason: q.reason }),
  },
};

// ───────── utils.cloudflare (28 §18.1) ─────────
/** Bridge ops cloudflare.destinations / .workers / .logpush_jobs / .set_worker_export and cloudflare_edge.http_log
 *  (capability cloudflare: "read"; setWorkerExport needs cloudflare: "admin"). */
const cloudflareUtils = {
  destinations: () => cur().call("cloudflare.destinations", {}),
  workers: () => cur().call("cloudflare.workers", {}),
  logpushJobs: () => cur().call("cloudflare.logpush_jobs", {}),
  edgeLog: async (id: string) => {
    try {
      const { http_log: l } = await cur().call<{ http_log: Obj | null }>(
        "cloudflare_edge.http_log",
        { id },
      );
      const cf = (l?.cloudflare ?? {}) as Obj;
      return (
        l && {
          rayId: l.edge_request_id,
          ts: Date.parse(l.ts as string),
          method: l.method,
          host: l.host,
          path: l.path,
          status: l.status,
          originStatus: cf.origin_status ?? null,
          colo: l.edge_region,
          cacheStatus: cf.cache_status ?? null,
          securityAction: cf.security_action ?? null,
          workerScript: cf.worker_script ?? null,
          totalMs: l.total_ms ?? null,
        }
      );
    } catch (e) {
      if ((e as { code?: string }).code === "not_found") return null;
      throw e;
    }
  },
  setWorkerExport: (worker: string, q: { traces?: boolean; logs?: boolean } = {}) =>
    cur().call("cloudflare.set_worker_export", { worker, traces: q.traces, logs: q.logs }),
};

// ───────── utils.legal (22 §18) ─────────
const legalDocument = (d: Obj) => ({
  id: d.id,
  number: d.number,
  type: d.type,
  title: d.title,
  status: d.status,
  partyId: d.party_id ?? null,
  partyName: d.party_name ?? null,
  version: d.current_version,
  effectiveAt: d.effective_at ?? null,
  expiresAt: d.expires_at ?? null,
  tags: d.tags ?? [],
});

const legalEnvelope = (e: Obj) => ({
  id: e.id,
  status: e.status,
  sentAt: e.sent_at ?? null,
  expiresAt: e.expires_at ?? null,
  signedAt: e.completed_at ?? null,
  sha256: e.sha256 ?? null,
});

/** Bridge ops legal_documents.list / create / get, legal_envelopes.request; dates are YYYY-MM-DD on both sides. */
const legal = {
  documents: async (
    q: { type?: string; party?: string; status?: string; tag?: string; limit?: number } = {},
  ) =>
    (
      await cur().call<{ documents: Obj[] }>("legal_documents.list", {
        type: q.type,
        party_id: q.party,
        status: q.status,
        tag: q.tag,
        limit: q.limit,
      })
    ).documents.map(legalDocument),
  issue: async (
    template: string,
    o: {
      party?: string | Obj;
      vars?: Obj;
      title?: string;
      locale?: string;
      effectiveAt?: string;
      expiresAt?: string;
      renewalDays?: number;
      tags?: readonly string[];
    } = {},
  ) => {
    const { document, version } = await cur().call<{ document: Obj; version: Obj }>(
      "legal_documents.create",
      {
        template,
        ...(typeof o.party === "string"
          ? { party_id: o.party }
          : { party: o.party && snakeKeys(o.party) }),
        vars: o.vars,
        title: o.title,
        locale: o.locale,
        effective_at: o.effectiveAt,
        expires_at: o.expiresAt,
        renewal_days: o.renewalDays,
        tags: o.tags,
        render: true,
      },
    );
    return { ...legalDocument(document), sha256: version.sha256 };
  },
  status: async (document: string) => {
    const r = await cur().call<{ document: Obj; version: Obj | null; envelope: Obj | null }>(
      "legal_documents.get",
      { id: document },
    );
    return {
      ...legalDocument(r.document),
      sha256: r.version?.sha256 ?? null,
      envelope: r.envelope ? legalEnvelope(r.envelope) : null,
    };
  },
  send: async (
    document: string,
    o: {
      signers: readonly Obj[];
      order?: string;
      message?: string;
      locale?: string;
      expiryDays?: number;
      reminderDays?: number;
      reminderMax?: number;
    },
  ) => {
    const { signers, ...rest } = o ?? {};
    const e = await cur().call<Obj>("legal_envelopes.request", {
      ...snakeKeys(rest),
      document_id: document,
      signers: signers?.map((s) => snakeKeys(s)),
    });
    return legalEnvelope(e);
  },
};

// ───────── utils.surveys (14 §10.4) ─────────
/** Bridge op surveys.link: a user's own link to a linked survey's platform form. */
const surveys = {
  link: async (
    survey: string,
    o: { userId?: string; anonymousId?: string; params?: Record<string, string> } = {},
  ) =>
    (
      await cur().call<{ url: string }>("surveys.link", {
        survey_id: survey,
        app_user_id: o.userId,
        anonymous_id: o.anonymousId,
        params: o.params,
      })
    ).url,
};

// ───────── utils.cap (12 §8) ─────────
/** Bridge op cap.verify: a visitor's Cap token checked with the customer's own Cap server. */
const cap = {
  verify: async (integration: string, token: string) => {
    const { risk_flags: riskFlags, ...r } = await cur().call<{
      success: boolean;
      error: string | null;
      unavailable: boolean;
      action: string | null;
      risk_flags: string[];
      behavior: Obj | null;
    }>("cap.verify", { integration, token });
    return { ...r, riskFlags };
  },
};

export const utils = {
  trace,
  now: () => Date.now(),
  today: () => startOfToday(cur().timezone),
  days: duration(86_400_000),
  hours: duration(3_600_000),
  minutes: duration(60_000),
  seconds: duration(1_000),
  time(v: unknown): number | null {
    if (typeof v === "number" && Number.isFinite(v)) return v < 1e11 ? Math.round(v * 1000) : v;
    if (typeof v !== "string" || !v.trim()) return null;
    if (/^-?\d+(\.\d+)?$/.test(v.trim())) return utils.time(Number(v));
    const t = Date.parse(v);
    return Number.isNaN(t) ? null : t;
  },
  int(v: unknown, fallback = 0): number {
    const n = Number.parseInt(String(v), 10);
    return Number.isNaN(n) ? fallback : n;
  },
  float(v: unknown, fallback = 0): number {
    const n = Number.parseFloat(String(v));
    return Number.isNaN(n) ? fallback : n;
  },
  bool: (v: unknown): boolean =>
    v === true ||
    (typeof v === "string" ? ["true", "1", "yes", "on"].includes(v.toLowerCase()) : v === 1),
  clamp: (n: number, min: number, max: number) => Math.min(max, Math.max(min, n)),
  hash: (input: string, algo: "sha256" | "murmur3" = "sha256") =>
    algo === "murmur3"
      ? murmur3(input).toString(16).padStart(8, "0")
      : createHash("sha256").update(input).digest("hex"),
  bucket: (key: string, salt = "") => bucket(salt, "b", key),
  uuid: () => crypto.randomUUID(),
  app: { db: appDb },
  fetch: netFetch,
  discordWebhook: discord,
  slackWebhook: slack,
  webhook: (
    url: string,
    body: Json,
    o: { method?: string; headers?: Record<string, string>; sign?: { secret: string } } = {},
  ) =>
    hook2result(
      netFetch(url, { method: o.method ?? "POST", headers: o.headers, json: body, sign: o.sign }),
    ),
  // 12 §2.5: sends through a notification_channel integration; the bridge refuses it on the request path
  notify: (
    integration: string,
    m: { title: string; text: string; severity?: string; url?: string; dedupKey?: string },
  ) =>
    cur().call("notify.send", {
      integration,
      title: m.title,
      text: m.text,
      severity: m.severity,
      url: m.url,
      dedup_key: m.dedupKey,
    }),
  file: (name: string, content: Body, contentType = "application/octet-stream") => ({
    name,
    contentType,
    data: bytes(content),
  }),
  verifyHmac,
  scratchpad,
  adSpend,
  annotations,
  metrics,
  obs,
  ket: { connect },
  railway: railwayUtils,
  cloudflare: cloudflareUtils,
  legal,
  surveys,
  cap,
  ext: new Proxy(
    {},
    {
      get:
        (_t, name: string) =>
        (args: Obj = {}) =>
          cur().call("ext.call", { name, args }),
    },
  ),
  async smartDecide(req: Obj): Promise<unknown> {
    const inv = cur();
    const { mode, input, instructions, timeoutMs, cacheTtlMs } = req;
    const sel =
      mode === "pickModel"
        ? { candidates: ((req.models as Obj).models ?? req.models) as Obj[] }
        : mode === "classify"
          ? { labels: req.labels }
          : { question: req.question };
    if (sel.candidates) sel.candidates = sel.candidates.map((m) => aliasName(m) as never);
    try {
      const r = await inv.call<{ choice: unknown }>("ai.smart_decide", {
        mode,
        ...sel,
        input: input ?? inv.decideInput,
        instructions,
        timeout_ms: timeoutMs,
        cache_ttl_ms: cacheTtlMs,
      });
      return r.choice ?? undefined;
    } catch (e) {
      // "never throws for deadline": any failure of the decision is "no decision"
      if (
        e instanceof KetError &&
        ["deadline_exceeded", "unavailable", "rate_limited"].includes(e.code)
      )
        return undefined;
      throw e;
    }
  },
};

// ───────── globals ─────────
export const secretsApi = {
  ref: (name: string) => `https://ket-secret.invalid/${name}`,
  get: async (name: string) => (await cur().call<{ value: string }>("secrets.get", { name })).value,
};

const rid = () => `evt_${crypto.randomUUID().replaceAll("-", "")}`;

export const events = defs(
  {
    event: (name: string) => defs({}, { trigger: `events.trigger:${name}` }),
    trigger(name: string, from: Obj = {}) {
      const isCtx = typeof from.toJSON === "function";
      const o = isCtx ? { user: from.user, data: (from.toJSON as () => Obj)() } : from;
      return cur().call("events.trigger", {
        name,
        user: o.user ? uref(o.user) : undefined,
        props: o.props,
        data: o.data,
        id: rid(),
        ts: (o.ts as number) ?? Date.now(),
      });
    },
  },
  { transform: "events.transform" },
);

export const users = defs(
  {
    async get(ref: unknown): Promise<Obj | null> {
      const inv = cur();
      const u = uref(ref);
      const snap = await inv.call<Obj | null>("users.get", {
        ref: typeof u === "string" ? { id: u } : u,
      });
      return snap && makeUser(inv, snap);
    },
  },
  {
    created: "users.created",
    identified: "users.identified",
    merged: "users.merged",
    deleted: "users.deleted",
  },
);

export const sessions = defs({}, { ended: "sessions.ended" });
export const cohorts = {
  cohort: (k: string) => defs({}, { entered: `cohorts.entered:${k}`, left: `cohorts.left:${k}` }),
};
export const crash = defs(
  {},
  {
    report: "crash.report",
    issueCreated: "crash.issueCreated",
    regressed: "crash.regressed",
    beforeGroup: "crash.beforeGroup",
  },
);
export const feedback = defs(
  {},
  { submitted: "feedback.submitted", surveyResponse: "feedback.surveyResponse" },
);
export const krm = defs(
  {},
  {
    statusChanged: "krm.statusChanged",
    checkChanged: "krm.checkChanged",
    configApplied: "krm.configApplied",
  },
);

export const railway = defs(
  {},
  {
    deployChanged: "railway.deployChanged",
    replicasChanged: "railway.replicasChanged",
    scaleApplied: "railway.scaleApplied",
  },
);

export const cloudflare = defs(
  {},
  {
    workerException: "cloudflare.workerException",
    deployChanged: "cloudflare.deployChanged",
    deliveryChanged: "cloudflare.deliveryChanged",
  },
);

export const ai = defs(
  {
    provider: (slug: string) =>
      defs(
        {},
        Object.fromEntries(
          ["convertRequest", "convertResponse", "convertStream", "convertError"].map((n) => [
            n,
            `ai.provider.${n}:${slug}`,
          ]),
        ),
      ),
    onRequest: defs(
      {},
      {
        initialPickModel: "ai.onRequest.initialPickModel",
        resolveAlias: "ai.onRequest.resolveAlias",
        beforeSend: "ai.onRequest.beforeSend",
        onError: "ai.onRequest.onError",
      },
    ),
    conversation: defs(
      {},
      {
        newMessage: "ai.conversation.newMessage",
        started: "ai.conversation.started",
        ended: "ai.conversation.ended",
      },
    ),
    eval: defs({}, { score: "ai.eval.score" }),
    dataset: defs({}, { preprocess: "dataset.preprocess" }),
    prompts: {
      async get(
        slug: string,
        opts: { label?: string; version?: number; variables?: Obj } = {},
      ): Promise<unknown> {
        const r = (await cur().call("ai.prompts.get", {
          prompt: slug,
          label: opts.label,
          version: opts.version,
          variables: opts.variables,
        })) as Obj;
        return {
          type: r.type,
          version: r.version,
          versionId: r.version_id,
          content: r.content ?? null,
          model: r.model ?? null,
          messages: r.messages,
        };
      },
    },
    async complete(req: Obj): Promise<unknown> {
      return cur().call("ai.complete", {
        model_alias: modelId(req.model),
        messages: req.messages,
        params: {
          max_tokens: req.maxTokens,
          temperature: req.temperature,
          reasoning_effort: req.reasoningEffort,
          timeout_ms: req.timeoutMs,
        },
      });
    },
  },
  {
    onResponse: "ai.onResponse",
    satisfactionEstimated: "ai.satisfactionEstimated",
    budgetExceeded: "ai.budgetExceeded",
  },
);

export const flags = {
  flag: (key: string) =>
    defs(
      {
        setState: (patch: {
          enabled?: boolean;
          rollout?: { ruleId?: string; percent: number };
          comment: string;
        }) =>
          cur()
            .call("flags.set_state", {
              key,
              enabled: patch.enabled,
              rollout: patch.rollout && {
                rule_id: patch.rollout.ruleId,
                percent: patch.rollout.percent,
              },
              comment: patch.comment,
            })
            .then(() => undefined),
        // incremental rollout plan of one rule (05 §5.1); plan/guards are the stored JSON shape
        rollout: (ruleId = "$default") => {
          const ref = { key, rule_id: ruleId };
          const act = (op: string) => (comment?: string) => cur().call(op, { ...ref, comment });
          return {
            get: () => cur().call("flags.get_rollout_plan", ref),
            set: (plan: Obj, opts?: { guards?: Obj[]; dryRun?: boolean }) =>
              cur().call("flags.set_rollout_plan", {
                ...ref,
                plan,
                guards: opts?.guards,
                dry_run: opts?.dryRun,
              }),
            pause: act("flags.pause_rollout"),
            resume: act("flags.resume_rollout"),
            cancel: act("flags.cancel_rollout"),
            advance: act("flags.advance_rollout"),
            // guarded rollouts (05 §5.2): run the guard checks now
            checkGuards: (opts?: { dryRun?: boolean }) =>
              cur().call("flags.check_rollout_guards", { ...ref, dry_run: opts?.dryRun }),
          };
        },
        // scheduled change (05 §5.3): patch = flags.update state fields and/or enabled, applied at `at`
        schedule: (patch: Obj, opts: { at: string; comment?: string; dryRun?: boolean }) =>
          cur().call("flags.schedule_change", {
            key,
            patch,
            run_at: opts.at,
            comment: opts.comment,
            dry_run: opts.dryRun,
          }),
        scheduledChanges: (opts?: { status?: string; limit?: number; after?: string }) =>
          cur().call("flags.list_scheduled_changes", { ...(opts ?? {}), key }),
      },
      { evaluate: `flags.evaluate:${key}` },
    ),
  rolloutPlans: (opts?: { key?: string; status?: string; limit?: number; after?: string }) =>
    cur().call("flags.list_rollout_plans", opts ?? {}),
  scheduledChanges: (opts?: { key?: string; status?: string; limit?: number; after?: string }) =>
    cur().call("flags.list_scheduled_changes", opts ?? {}),
  scheduledChange: (id: string) => ({
    get: () => cur().call("flags.get_scheduled_change", { id }),
    update: (o: { at?: string; patch?: Obj; comment?: string }) =>
      cur().call("flags.update_scheduled_change", {
        id,
        run_at: o.at,
        patch: o.patch,
        comment: o.comment,
      }),
    cancel: (comment?: string) => cur().call("flags.cancel_scheduled_change", { id, comment }),
  }),
  async get(key: string, user?: unknown) {
    return (
      await cur().call<{ value: unknown }>("flags.evaluate", {
        key,
        user: user ? uref(user) : undefined,
      })
    ).value;
  },
  override: (user: unknown, key: string, variant: string | null, opts?: { ttlMs?: number }) =>
    flagsApi(cur(), uref(user)).set(key, variant as string, opts),
};

export const journeys = {
  /** A custom journey node (05 §11.1.1): the definition rides on the hook's `node` option (manifest). */
  node(slug: string, def: Obj) {
    const id = `journeys.node:${slug}`;
    return Object.defineProperty({}, "run", {
      enumerable: true,
      configurable: true,
      get: () => slot(id),
      set: (h: unknown) => {
        register(id, h);
        const s = registry.get(id);
        if (s) s.options = { ...s.options, node: def };
      },
    });
  },
  async enroll(journey: string, user: unknown, vars?: Obj) {
    return (
      await cur().call<{ status: string }>("journeys.enroll", { journey, user: uref(user), vars })
    ).status;
  },
};

interface SendReq {
  template: string;
  user: unknown;
  channel?: string;
  vars?: Obj;
  event?: Obj;
  locale?: string;
  idempotencyKey?: string;
}

export const messaging = defs(
  {
    /** A script email provider (05 §11.4.1): the definition rides on the send registration's options. */
    provider(slug: string, def: Obj) {
      const sendId = `messaging.provider.send:${slug}`;
      const hooks = defs({}, { send: sendId, callback: `messaging.provider.callback:${slug}` });
      const send = Object.getOwnPropertyDescriptor(hooks, "send") as PropertyDescriptor;
      Object.defineProperty(hooks, "send", {
        ...send,
        set: (h: unknown) => {
          send.set?.(h);
          addOptions(sendId, { provider: def });
        },
      });
      return hooks;
    },
    /** Transactional send (bridge op messages.send, 05 §11.3.1); the key defaults to `<invocation key>:<hook>:<seq>`. */
    async send(req: SendReq) {
      const inv = cur();
      const r = await inv.call<{
        delivery_id: string;
        status: string;
        reason?: string | null;
        replayed: boolean;
      }>("messages.send", {
        template: req.template,
        user: uref(req.user),
        channel: req.channel,
        vars: req.vars,
        event: req.event,
        locale: req.locale,
        idem: req.idempotencyKey ?? inv.nextIdem(),
      });
      return {
        deliveryId: r.delivery_id,
        status: r.status,
        ...(r.reason ? { reason: r.reason } : {}),
        replayed: r.replayed,
      };
    },
  },
  { beforeSend: "messaging.beforeSend" },
);

export const schedules = {
  cron(name: string, expr: string, opts?: { timezone?: string }) {
    schedulesList.push({ name, cron: expr, tz: opts?.timezone });
    return defs({}, { run: `schedules.cron:${name}` });
  },
};

export const jobs = {
  job: (name: string) => defs({}, { run: `jobs.run:${name}` }),
  enqueue(name: string, args: Obj = {}, o: Obj = {}) {
    return cur().call("jobs.enqueue", {
      name,
      args,
      delay_ms: o.delayMs,
      run_at: o.runAt,
      unique_key: o.uniqueKey,
      max_attempts: o.maxAttempts,
      user: o.user ? uref(o.user) : undefined,
    });
  },
};

// 05 §8: experiments and their stats engine (bridge ops = the experiments.* / metrics.* Ops)
export const experiments = {
  get: (key: string) => cur().call("experiments.get", { id: key }),
  list: (o: { status?: string; limit?: number; after?: string } = {}) =>
    cur().call("experiments.list", { status: o.status, limit: o.limit, after: o.after }),
  async results(key: string) {
    const r = await cur().call<{ results: unknown[] }>("experiments.results", {
      id: key,
      limit: 1,
    });
    return r.results[0] ?? null;
  },
  analyze: (key: string) => cur().call("experiments.analyze", { id: key }),
  readout: (key: string) => cur().call("experiments.readout", { id: key }),
  start: (key: string) => cur().call("experiments.start", { id: key }),
  restart: (key: string) => cur().call("experiments.restart", { id: key }),
  stop: (key: string) => cur().call("experiments.stop", { id: key }),
  async conclude(key: string, variant: string, o: { applyFlag?: boolean; comment?: string } = {}) {
    return (
      await cur().call<{ experiment: unknown }>("experiments.conclude", {
        id: key,
        variant,
        apply_flag: o.applyFlag,
        comment: o.comment,
      })
    ).experiment;
  },
  async compute(input: Obj) {
    return (await cur().call<{ result: unknown }>("experiments.compute", input)).result;
  },
  power: (o: Obj) =>
    cur().call("experiments.power", {
      metric: o.metric,
      days: o.days,
      mean: o.mean,
      sd: o.sd,
      mde: o.mde,
      n_per_arm: o.nPerArm,
      alpha: o.alpha,
      power: o.power,
      arms: o.arms,
    }),
  metrics: (o: { limit?: number; after?: string } = {}) =>
    cur().call("metrics.list", { limit: o.limit, after: o.after }),
};

// 05 §8.6: behavior policies (bridge ops = the policies.* Ops, capability `policies`)
// a user as the policies.* Ops take it: user_id (usr_ id) and/or app_user_id (the bucketing unit)
function policyUser(u: unknown): Obj {
  if (typeof u === "string") return u.startsWith("usr_") ? { user_id: u } : { app_user_id: u };
  const o = (u ?? {}) as { id?: string; appId?: string | null };
  if (!o.id && !o.appId) throw new KetError("invalid_input", "expected a user (usr_… id or appId)");
  return { user_id: o.id || undefined, app_user_id: o.appId || undefined };
}

function policyHandle(key: string) {
  return defs(policyOps(key), {
    target: `policies.target:${key}`,
    decide: `policies.decide:${key}`,
  });
}

function policyOps(key: string) {
  return {
    get: () => cur().call("policies.get", { id: key }),
    async update(patch: Obj) {
      const targets = patch.targets as ReadonlyArray<{ key: string; weight: number }> | undefined;
      const { status, ...rest } = patch;
      if (Object.keys(rest).length > 0 || status === undefined)
        await cur().call("policies.update", {
          id: key,
          preset: patch.preset,
          explore_bp: patch.exploreBp,
          holdout_bp: patch.holdoutBp,
          delta_source: patch.deltaSource,
          min_margin_z: patch.minMarginZ,
          caps: patch.caps,
          target_weights: targets
            ? Object.fromEntries(targets.map((t) => [t.key, t.weight]))
            : undefined,
        });
      // "active" starts a draft and resumes a paused or halted policy; "paused" pauses it
      if (status === "active") await cur().call("policies.start", { id: key });
      else if (status === "paused") await cur().call("policies.pause", { id: key });
      else if (status !== undefined)
        throw new KetError("invalid_input", 'status must be "active" or "paused"');
    },
    start: () => cur().call("policies.start", { id: key }),
    pause: () => cur().call("policies.pause", { id: key }),
    resume: () => cur().call("policies.resume", { id: key }),
    halt: (o: { note?: string } = {}) => cur().call("policies.halt", { id: key, note: o.note }),
    assign: (o: { mode?: "full" | "incremental"; wait?: boolean } = {}) =>
      cur().call("policies.assign", { id: key, mode: o.mode, wait: o.wait }),
    preview: (o: { sample?: number; minMarginZ?: number } = {}) =>
      cur().call("policies.preview", { id: key, sample: o.sample, min_margin_z: o.minMarginZ }),
    fit: (o: { wait?: boolean } = {}) => cur().call("policies.fit", { id: key, wait: o.wait }),
    model: (version?: number) => cur().call("policies.model", { id: key, version }),
    models: (o: { limit?: number; after?: string } = {}) =>
      cur().call("policies.models", { id: key, limit: o.limit, after: o.after }),
    async assignment(user: unknown) {
      const r = await cur().call<{ assignment: unknown }>("policies.assignment", {
        id: key,
        ...policyUser(user),
      });
      return r.assignment ?? null;
    },
    explain: (user: unknown) => cur().call("policies.explain", { id: key, ...policyUser(user) }),
    // 05 §8.6.5: the policy's experiment (policy vs explore vs holdout) and its guardrails
    results: () => cur().call("policies.results", { id: key }),
    check: () => cur().call("policies.check", { id: key }),
  };
}

export const policies = {
  policy: policyHandle,
  list: (o: { status?: string; limit?: number; after?: string } = {}) =>
    cur().call("policies.list", { status: o.status, limit: o.limit, after: o.after }),
};

// 02 §9.6: behavior vectors (Op behavior.vector_get, users: "read") and clusters (#154, policies: "read")
type Dim = { dim: string; value: number };
export const behavior = {
  async vector(user: unknown, space: string) {
    const out = (await cur().call("behavior.vector", { user_id: uref(user), space })) as {
      vectors: ReadonlyArray<{
        space_key: string;
        model_version: number;
        cluster: number;
        dims: string[];
        vec: number[];
      }>;
    };
    const v = out.vectors[0];
    if (!v) return null;
    const top = v.dims
      .map((d, i) => [d, v.vec[i] ?? 0] as const)
      .sort((a, b) => Math.abs(b[1]) - Math.abs(a[1]))
      .slice(0, 32);
    return {
      space: v.space_key,
      modelVersion: v.model_version,
      cluster: v.cluster,
      dims: Object.fromEntries(top),
    };
  },
  async clusters(space: string, o: { version?: number } = {}) {
    const out = (await cur().call("behavior.clusters", { id: space, version: o.version })) as {
      model_version: number | null;
      k: number;
      clusters: ReadonlyArray<{
        cluster: number;
        share: number;
        vectors: number | null;
        centroid: number[];
        top: Dim[];
      }>;
    };
    return {
      modelVersion: out.model_version,
      k: out.k,
      clusters: out.clusters.map((c) => ({
        cluster: c.cluster,
        share: c.share,
        vectors: c.vectors,
        centroid: c.centroid,
        top: Object.fromEntries(c.top.map((t) => [t.dim, t.value])),
      })),
    };
  },
};

export const computed = {
  // shortcut: value()'s ttlMs option is not forwarded; the dispatcher (#49) owns the cache TTL
  value: (key: string) => defs({}, { compute: `computed.compute:${key}` }),
  set: (
    key: string,
    value: unknown,
    o: { user?: unknown; ttlMs?: number; public?: boolean } = {},
  ) =>
    cur()
      .call("computed.set", {
        key,
        value,
        user: o.user ? uref(o.user) : undefined,
        ttl_ms: o.ttlMs,
        public: o.public,
      })
      .then(() => undefined),
  async get(key: string, o: { user?: unknown } = {}) {
    return (
      (
        await cur().call<{ value?: unknown }>("computed.get", {
          key,
          user: o.user ? uref(o.user) : undefined,
        })
      )?.value ?? undefined
    );
  },
  delete: (key: string, o: { user?: unknown } = {}) =>
    cur()
      .call("computed.delete", { key, user: o.user ? uref(o.user) : undefined })
      .then(() => undefined),
};

export const http = { route: (spec: string) => defs({}, { handle: `http.route:${spec}` }) };
// UI Kit (19 §8): script-driven props of a custom UI, keyed by the item's repo path
export const ui = { item: (path: string) => defs({}, { props: `ui.props:${path}` }) };
export const webhooks = {
  incoming: (name: string) => defs({}, { receive: `webhooks.receive:${name}` }),
};

// 15 §10: saved insights as tables and files (capability insights: "read"; both run the insights.export Op as the
// script, so PII-tagged breakdowns are masked unless the script holds pii: true)
interface ExportAnswer {
  name: string;
  content_type: string;
  rows: number | null;
  truncated: boolean;
  export_id?: string;
  content_base64?: string;
}
const insightOpts = (o: Obj) => {
  const v: Obj = {};
  if (typeof o.range === "string") v.date_from = `-${o.range}`;
  if (o.dateFrom) v.date_from = o.dateFrom;
  if (o.dateTo) v.date_to = o.dateTo;
  if (o.interval) v.interval = o.interval;
  if (o.filters) v.filters = o.filters;
  return { variables: v, params: o.params, timezone: o.timezone };
};
const exportFile = async (args: Obj) =>
  exported(await cur().call<ExportAnswer>("insights.export", { ...args, inline: true }));
function exported(r: ExportAnswer): ExportAnswer & { data: Uint8Array } {
  if (!r.content_base64)
    throw new KetError("invalid_input", `${r.name} is over 8 MiB: export it with the API instead`);
  return { ...r, data: unb64(r.content_base64) };
}
/** The table of an insight exported as json. */
function insightTable(answer: ExportAnswer) {
  const r = exported(answer);
  const t = JSON.parse(new TextDecoder().decode(r.data)) as { columns: Json[]; rows: Json[][] };
  return {
    columns: t.columns,
    data: t.rows,
    meta: { name: r.name, rows: r.rows, truncated: r.truncated },
  };
}
export const insights = {
  // store: false: no stored file, exr_ row or link per read (scripts call this from routes and hooks)
  run: async (id: string, o: Obj = {}) =>
    insightTable(
      await cur().call<ExportAnswer>("insights.export", {
        insight_id: id,
        format: "json",
        store: false,
        inline: true,
        ...insightOpts(o),
      }),
    ),
  async export(target: { insight?: string; dashboard?: string; report?: string }, o: Obj = {}) {
    if (target.report) {
      // a report run's frozen results as a file (reports.export, written within the call)
      const r = await cur().call<ExportAnswer>("reports.export", {
        id: target.report,
        run_id: o.runId,
        format: o.format,
        theme: o.theme,
        inline: true,
      });
      if (!r.content_base64)
        throw new KetError(
          "invalid_input",
          `${r.name} is over 8 MiB: export it with the API instead`,
        );
      return { name: r.name, contentType: r.content_type, data: unb64(r.content_base64) };
    }
    if (target.dashboard) {
      // a dashboard export runs in the background; wait writes it within the bridge call
      const r = await cur().call<ExportAnswer & { status: string; error?: string }>(
        "dashboards.export",
        {
          id: target.dashboard,
          format: o.format,
          theme: o.theme,
          locale: o.locale,
          timezone: o.timezone,
          variables: insightOpts(o).variables,
          wait: true,
          inline: true,
        },
      );
      if (r.status !== "done") throw new KetError("export_failed", r.error ?? `${r.name} failed`);
      if (!r.content_base64)
        throw new KetError(
          "invalid_input",
          `${r.name} is over 8 MiB: export it with the API instead`,
        );
      return { name: r.name, contentType: r.content_type, data: unb64(r.content_base64) };
    }
    const include =
      o.table === undefined && o.chart === undefined
        ? undefined
        : { table: o.table, chart: o.chart };
    const r = await exportFile({
      insight_id: target.insight,
      format: o.format,
      theme: o.theme,
      scale: o.scale,
      width: o.width,
      height: o.height,
      locale: o.locale,
      include,
      ...insightOpts(o),
    });
    return { name: r.name, contentType: r.content_type, data: r.data };
  },
};
