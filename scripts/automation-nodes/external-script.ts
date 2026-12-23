// A workflow tool as an external script of Ket (docs/scripts/external-scripts.md): register, update, test and delete
// the script behind a trigger, and check the signature of what Ket sends. The tool's HTTP client comes in as `Send`.
import { createHash, createHmac, timingSafeEqual } from "node:crypto";

export type Json = Record<string, unknown>;

/** One call of Ket's REST API: the status and the parsed JSON body, also of an error answer. */
export type Send = (
  method: "GET" | "POST" | "DELETE",
  path: string,
  body?: Json,
) => Promise<{ status: number; body: unknown }>;

export interface Credentials {
  orgId: string;
  projectId: string;
  envId: string;
  signingSecret?: string;
}

/** A hook as the trigger's settings hold it; `hook` ends with `:` when it takes a name (`key`). */
export interface HookSetting {
  hook: string;
  key?: string;
  durable?: boolean;
  cron?: string;
  timezone?: string;
  nodeName?: string;
  nodeOutputs?: string;
}

export interface Registration {
  /** the integration kind in Ket: `n8n` or `activepieces` */
  kind: string;
  slug: string;
  name: string;
  integration: string;
  /** where Ket reaches the tool, used when the integration does not exist yet */
  baseUrl: string;
  /** `path` for n8n, `url` for Activepieces */
  target: Json;
  hooks: HookSetting[];
  timeoutMs?: number;
  fullPii?: boolean;
}

export interface Hook {
  label: string;
  value: string;
  description: string;
}

export class KetError extends Error {
  constructor(
    message: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = "KetError";
  }
}

const isObject = (v: unknown): v is Json => typeof v === "object" && v !== null;
const text = (v: unknown) => (typeof v === "string" ? v : "");
const seg = encodeURIComponent;

/** What went wrong and how to fix it, from Ket's problem document or an answer that is not Ket's. */
export function problem(status: number, body: unknown): KetError {
  if (!isObject(body) || typeof body.code !== "string") {
    return new KetError(
      `HTTP ${status} from an address that is not Ket's API. Check the Ket URL of the credential, and that the proxy in front of Ket passes /api through.`,
      status,
    );
  }
  const details = isObject(body.details) ? body.details : {};
  const errors = (Array.isArray(details.errors) ? details.errors : [])
    .filter(isObject)
    .map((e) => `${text(e.path)} ${text(e.message)}`.trim());
  if (typeof details.permission === "string") {
    errors.push(`the API key needs the permission ${details.permission}`);
  }
  const fix = isObject(body.fix) ? text(body.fix.text) : "";
  const what = [text(body.title) || body.code, errors.join("; ")].filter(Boolean).join(": ");
  return new KetError(fix ? `${what.replace(/\.$/, "")}. ${fix}` : what, status);
}

type Method = Parameters<Send>[0];

/** The answer, or null when Ket answers `except`; every other error status throws. */
async function callExcept(except: number, send: Send, method: Method, path: string, body?: Json) {
  const res = await send(method, `/api/v1${path}`, body);
  if (res.status === except) return null;
  if (res.status < 200 || res.status > 299) throw problem(res.status, res.body);
  return isObject(res.body) ? res.body : {};
}

const call = async (send: Send, method: Method, path: string, body?: Json): Promise<Json> =>
  (await callExcept(0, send, method, path, body)) ?? {};

const find = (send: Send, path: string) => callExcept(404, send, "GET", path);

/** A script slug that stays the same for one trigger: lowercase, unique per `parts`. */
export const slugFor = (kind: string, ...parts: string[]) =>
  `${kind}-${createHash("sha256").update(parts.join("\n")).digest("hex").slice(0, 12)}`;

/** The hooks a workflow may handle (Ket's own list, so a newer Ket offers its new ones). */
export async function listHooks(send: Send, c: Credentials): Promise<Hook[]> {
  const { hooks } = await call(send, "GET", `/projects/${seg(c.projectId)}/script_hooks`);
  return (Array.isArray(hooks) ? hooks : [])
    .filter((h): h is Json => isObject(h) && typeof h.external_id === "string")
    .map((h) => ({
      label: h.external_mode === "reply" ? `${h.external_id} (answers)` : text(h.external_id),
      value: `${h.external_id}${h.keyed ? ":" : ""}`,
      description: text(h.fires),
    }));
}

const isReply = (h: HookSetting) => h.hook.startsWith("journeys.node");

/** The text of `ket.external.json`. */
export function manifest(r: Registration): string {
  if (r.hooks.length === 0) throw new KetError("Add at least one hook to the trigger.");
  const hooks = r.hooks.map((h) => {
    const key = h.key?.trim() ?? "";
    if (h.hook.endsWith(":") && !key) {
      throw new KetError(`The hook ${h.hook.slice(0, -1)} needs a name: fill in its Name field.`);
    }
    const id = h.hook.endsWith(":") ? h.hook + key : h.hook;
    if (id.startsWith("schedules.cron:") && !h.cron?.trim()) {
      throw new KetError(`${id} needs a cron expression, for example 0 3 * * *.`);
    }
    const outputs = (h.nodeOutputs ?? "")
      .split(",")
      .map((o) => o.trim())
      .filter(Boolean);
    return {
      id,
      // only a .background hook can choose; the others always are
      ...(h.durable && h.hook.includes(".background") ? { durable: true } : {}),
      ...(id.startsWith("schedules.cron:")
        ? { cron: h.cron?.trim(), ...(h.timezone?.trim() ? { timezone: h.timezone.trim() } : {}) }
        : {}),
      ...(isReply(h)
        ? {
            node: {
              name: h.nodeName?.trim() || key,
              ...(outputs.length ? { outputs } : {}),
            },
          }
        : {}),
    };
  });
  return JSON.stringify(
    {
      hooks,
      external: {
        integration: r.integration,
        ...r.target,
        mode: r.hooks.some(isReply) ? "reply" : "async",
        ...(r.timeoutMs ? { timeout_ms: r.timeoutMs } : {}),
        pii: r.fullPii ? "full" : "masked",
      },
    },
    null,
    2,
  );
}

const trimmed = (url: string) => url.replace(/\/+$/, "");

/** Adds the integration when there is none; returns what to warn about. */
async function ensureIntegration(send: Send, c: Credentials, r: Registration): Promise<string[]> {
  const path = `/orgs/${seg(c.orgId)}/integrations`;
  const scope = `project_id=${seg(c.projectId)}&env_id=${seg(c.envId)}`;
  const found = await find(send, `${path}/${seg(r.integration)}?${scope}`);
  if (found) {
    if (found.kind === r.kind) {
      // a full URL on another origin is refused by Ket; a path would silently go to the other server
      const address = trimmed(text(isObject(found.config) ? found.config.base_url : null));
      if (!("path" in r.target) || !address || address === trimmed(r.baseUrl)) return [];
      return [
        `the integration ${r.integration} in Ket sends to ${address}, but this server's address is ${r.baseUrl}. If ${address} is another server, set another Integration Name in the trigger's options; if it is this server's internal address, all is well`,
      ];
    }
    throw new KetError(
      `The integration ${r.integration} in Ket is of the kind ${text(found.kind)}, not ${r.kind}. Use another integration name in the trigger.`,
    );
  }
  const host = new URL(r.baseUrl).hostname;
  if (/^(localhost|127\..*|\[::1\]|0\.0\.0\.0)$/.test(host)) {
    throw new KetError(
      `Ket cannot reach this server at ${r.baseUrl}. Give the server its public address (n8n: WEBHOOK_URL, Activepieces: AP_FRONTEND_URL), or add an integration named ${r.integration} under Settings → Integrations in Ket with an address Ket can reach.`,
    );
  }
  // 409: two triggers turned on at once, the other one added it
  await callExcept(409, send, "POST", path, {
    kind: r.kind,
    name: r.integration,
    project_id: c.projectId,
    config: { base_url: r.baseUrl },
    credentials: { signing_secret: c.signingSecret },
  });
  return [];
}

function checkSecret(secret: string | undefined): string {
  if (secret && secret.length >= 16) return secret;
  throw new KetError(
    "The Ket credential has no signing secret of 16 characters or more. Set one (for example the output of `openssl rand -hex 32`), the same as in the integration in Ket.",
  );
}

/** Runs `step`; when it fails, deletes the script this call created. */
async function orDelete<T>(send: Send, c: Credentials, id: string | null, step: () => Promise<T>) {
  let done = false;
  try {
    const out = await step();
    done = true;
    return out;
  } finally {
    // the failure of the step is the one to report
    if (!done && id) await unregister(send, c, id).catch(() => undefined);
  }
}

/** Creates the script and a version of it; `created` tells a caller that fails later what to clean up. */
async function upload(send: Send, c: Credentials, r: Registration) {
  checkSecret(c.signingSecret);
  const file = manifest(r);
  const notes = await ensureIntegration(send, c, r);
  const scripts = `/projects/${seg(c.projectId)}/scripts`;
  let script = await find(send, `${scripts}/${seg(r.slug)}`);
  const created = script === null;
  script ??= await call(send, "POST", scripts, {
    slug: r.slug,
    name: r.name.slice(0, 200),
    runtime: "external",
    description: `Added by the Ket trigger in ${r.kind}; turning the workflow off deletes it.`,
  });
  if (script.runtime !== "external") {
    throw new KetError(`The script ${r.slug} in Ket is not an external script. Rename it.`);
  }
  const id = text(script.id);
  return orDelete(send, c, created ? id : null, async () => {
    const version = await call(send, "POST", `${scripts}/${seg(id)}/versions`, {
      files: { "ket.external.json": file },
      message: `From ${r.kind}`,
    });
    if (version.status !== "ready") {
      const diagnostics = (Array.isArray(version.diagnostics) ? version.diagnostics : [])
        .filter(isObject)
        .map((d) => text(d.message));
      throw new KetError(`Ket refused the script: ${diagnostics.join("; ") || version.status}`);
    }
    return { id, created, versionId: text(version.id), notes };
  });
}

/**
 * Creates or updates the script of a trigger and makes it live in the credential's environment. `notes` are
 * warnings for the tool's log: why the script is not live yet (an approval, a pull request), another server's address.
 */
export async function register(
  send: Send,
  c: Credentials,
  r: Registration,
): Promise<{ scriptId: string; notes: string[] }> {
  const { id, created, versionId, notes } = await upload(send, c, r);
  return orDelete(send, c, created ? id : null, async () => {
    const out = await call(
      send,
      "POST",
      `/environments/${seg(c.envId)}/scripts/${seg(id)}/deploy`,
      {
        version_id: versionId,
        reason: `Turned on in ${r.kind}`,
      },
    );
    const pr =
      isObject(out.forge) && isObject(out.forge.pull_request) ? out.forge.pull_request : null;
    if (pr) notes.push(`it starts when the pull request ${text(pr.url)} is merged`);
    else if (out.deploy_request)
      notes.push("it starts when a second member approves the deploy request in Ket");
    return { scriptId: id, notes };
  });
}

/** An undeployed copy of the script for a test in the tool's editor: real events do not reach it. */
export async function registerTest(send: Send, c: Credentials, r: Registration) {
  const { id, versionId, notes } = await upload(send, c, r);
  return { scriptId: id, versionId, notes };
}

/** Sends the first hook once to the tool's test address: the latest such event of the environment, else a sample. */
export async function sendTest(
  send: Send,
  c: Credentials,
  r: Registration,
  versionId: string,
  testUrl: boolean,
) {
  const hook = (JSON.parse(manifest(r)) as { hooks: { id: string }[] }).hooks[0].id;
  const env = `/environments/${seg(c.envId)}`;
  const events = "events.trigger.background:";
  const name = hook.startsWith(events) ? hook.slice(events.length) : null;
  let input: Json = {
    fixture: {
      user: { id: "usr_sample", appId: "user_42", props: { plan: "pro" } },
      ...(name ? { event: { name, props: {} } } : {}),
      input: {},
      vars: {},
    },
  };
  if (name) {
    const latest = await call(send, "POST", `${env}/events/search`, { events: [name], limit: 1 })
      // a key without events:read still gets the sample
      .catch(() => ({}) as Json);
    const event = Array.isArray(latest.events) ? latest.events[0] : null;
    if (isObject(event) && typeof event.uuid === "string")
      input = { from: { event_id: event.uuid } };
  }
  const out = await call(send, "POST", `${env}/scripts/test`, {
    version_id: versionId,
    hook,
    ...input,
    ...(testUrl ? { test_url: true } : {}),
  });
  if (out.status !== "ok") {
    const why = isObject(out.error) ? text(out.error.message) : "";
    throw new KetError(`Ket's test call failed (${text(out.status)}): ${why}`);
  }
}

/** Whether the script is still there. */
export async function exists(send: Send, c: Credentials, scriptId: string): Promise<boolean> {
  return (await find(send, `/projects/${seg(c.projectId)}/scripts/${seg(scriptId)}`)) !== null;
}

/** Deletes the script; one that is gone already is fine. */
export async function unregister(send: Send, c: Credentials, scriptId: string): Promise<void> {
  await callExcept(404, send, "DELETE", `/projects/${seg(c.projectId)}/scripts/${seg(scriptId)}`);
}

const signingKey = (secret: string) =>
  secret.startsWith("whsec_") ? Buffer.from(secret.slice(6), "base64") : Buffer.from(secret);

/**
 * The `data` of a hook's request, once its Standard Webhooks signature and age are checked; throws a KetError
 * otherwise. `delivery_id` is the signed `webhook-id`, the same for every attempt (`invocation_id` is not).
 */
export function verify(
  headers: Record<string, unknown>,
  rawBody: string | Buffer,
  secret: string | undefined,
  maxAgeS: number,
  now = Date.now(),
): Json {
  const id = text(headers["webhook-id"]);
  const ts = text(headers["webhook-timestamp"]);
  const signatures = text(headers["webhook-signature"]);
  if (!id || !ts || !signatures) {
    throw new KetError("The request has no Ket signature: only Ket may call this address.");
  }
  const expected = createHmac("sha256", signingKey(checkSecret(secret)))
    .update(`${id}.${ts}.`)
    .update(rawBody)
    .digest();
  const signed = signatures.split(" ").some((s) => {
    const given = Buffer.from(s.replace(/^v1,/, ""), "base64");
    return (
      s.startsWith("v1,") && given.length === expected.length && timingSafeEqual(given, expected)
    );
  });
  if (!signed) {
    throw new KetError(
      "The signature does not match: the signing secret of the Ket credential must be the one of the integration in Ket (Settings → Integrations).",
    );
  }
  if (maxAgeS > 0 && !(Math.abs(now / 1000 - Number(ts)) <= maxAgeS)) {
    throw new KetError(
      `The request is older than ${maxAgeS} s, or the clocks of the two servers differ. Set both with NTP, or raise the maximum age in the trigger.`,
    );
  }
  const body: unknown = JSON.parse(rawBody.toString());
  if (!isObject(body)) throw new KetError("The request body is not a JSON object.");
  return { ...(isObject(body.data) ? body.data : body), delivery_id: id };
}

/**
 * What the trigger hands to the workflow: `data` with the whole `ctx` when Ket had to cut it (`get` reads its
 * single-use link; the cut one stays when that fails).
 */
export async function output(data: Json, get: ((url: string) => Promise<unknown>) | null) {
  if (!get || data.ctx_truncated !== true || typeof data.ctx_url !== "string") return data;
  try {
    const ctx = await get(data.ctx_url);
    return isObject(ctx) ? { ...data, ctx, ctx_truncated: false, ctx_url: null } : data;
  } catch {
    return data;
  }
}
