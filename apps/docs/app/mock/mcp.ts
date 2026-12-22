// The MCP shim (30 §8.5): JSON-RPC answered the way `Ket.MCP.handle/2` does — both protocol eras, `tools/list`
// filtering by profile, toolsets and read-only, `tools/call` mapped to the tool's Op on the mock engine and
// formatted like `Ket.MCP.tool_result/1`, the confirmation flow of 07 §4.7 (a proposal a member approves, then a
// call with `confirmation_id`). Checked against the goldens exported from Ket's MCP tests (`data/mcp.json`).
import type { CallResult, Engine, Problem } from "./engine.ts";
import { canonical } from "./engine.ts";
import { prng, typeId } from "./ids.ts";
import { isObj } from "./schema.ts";
import type { MockTool, Obj } from "./types.ts";

export interface McpCtx {
  era: "legacy" | "modern";
  /** the negotiated protocol version (initialize) */
  version?: string;
  profile?: "docs";
  /** default `["core"]` */
  toolsets?: string[] | "all";
  readOnly?: boolean;
  /** false: the public docs profile without a token */
  actor?: boolean;
}

interface Proposal {
  id: string;
  tool: string;
  op: string;
  digest: string;
  status: "pending" | "approved" | "rejected" | "used";
  expires_at: string;
}

const SERVER_INFO_KEY = "io.modelcontextprotocol/serverInfo";
const LIST_TTL = 300_000;
const PROPOSAL_MS = 600_000;

export interface McpDeps {
  /** the tool definitions of one toolset (`tools/list` entries) */
  toolset: (name: string) => Promise<Obj[]>;
  now?: () => number;
  /** the approve link's origin; code and UI show `<your-ket-url>` */
  base?: string;
}

export function createMcp(engine: Engine, deps: McpDeps) {
  const { index } = engine;
  const now = deps.now ?? (() => Date.now());
  const rand = prng(7);
  const base = deps.base ?? "<your-ket-url>";
  const tools = new Map(index.tools.map((t) => [t.name, t]));
  const sets = new Map<string, Promise<Obj[]>>();
  let proposals = new Map<string, Proposal>();
  const serverInfo = index.mcp.server_info;
  const compat = index.mcp.protocol_versions.filter((v) => v < "2026");

  const defs = (set: string) => {
    let p = sets.get(set);
    if (!p) {
      p = deps.toolset(set);
      sets.set(set, p);
    }
    return p;
  };

  const allowed = (t: MockTool, ctx: McpCtx) =>
    (ctx.profile !== "docs" || t.toolset === "docs" || t.op === "ops.describe") &&
    (!ctx.readOnly || (t.risk === "read" && t.op !== "ops.call")) &&
    (ctx.actor !== false || t.toolset === "docs");
  const inSets = (t: MockTool, sets: string[] | "all") =>
    sets === "all" ||
    sets.includes("all") ||
    sets.includes(t.toolset) ||
    (t.core && sets.includes("core"));

  /** The tools `tools/list` shows for `ctx`, as full definitions in catalog order. */
  async function listed(ctx: McpCtx): Promise<Obj[]> {
    const pick = index.tools.filter((t) => allowed(t, ctx) && inSets(t, ctx.toolsets ?? ["core"]));
    const out: Obj[] = [];
    for (const t of pick) {
      const def = (await defs(t.toolset)).find((d) => d.name === t.name);
      if (def) out.push(def);
    }
    return out;
  }

  const capabilities = (ctx: McpCtx) => ({
    tools: { listChanged: false },
    resources: { subscribe: false, listChanged: false },
    completions: {},
    ...(ctx.profile === "docs" ? {} : { prompts: { listChanged: false } }),
  });
  const instructions = (ctx: McpCtx) =>
    ctx.profile === "docs"
      ? "Ket docs: docs_search to find pages, docs_read to read one, docs_sections to browse the tree, docs_script_api for the script API, ops_describe for one API operation."
      : "Ket: product analytics, feature flags, crash reporting, scripts and an AI proxy, self-hosted. Start with projects_list, then environments_list; environment tools take env_id. tools/list shows the core tools: find others with ops_search and run them with ops_call, or reconnect with ?toolsets=all. docs_search answers how-to questions.";
  const cacheable = (r: Obj, ctx: McpCtx) =>
    ctx.era === "legacy" ? r : { ...r, ttlMs: LIST_TTL, cacheScope: "private" };
  const docsOnly = (uri: unknown) => typeof uri === "string" && uri.startsWith("ket://docs/");

  type Out = { ok: Obj } | { error: [number, string, unknown?] };
  async function dispatch(method: string, params: Obj, ctx: McpCtx): Promise<Out> {
    switch (method) {
      case "server/discover":
        return {
          ok: {
            supportedVersions: index.mcp.protocol_versions,
            capabilities: capabilities(ctx),
            serverInfo,
            instructions: instructions(ctx),
            ttlMs: LIST_TTL,
            cacheScope: "public",
          },
        };
      case "initialize":
        return {
          ok: {
            protocolVersion: ctx.version ?? compat[0],
            capabilities: capabilities(ctx),
            serverInfo,
            instructions: instructions(ctx),
          },
        };
      case "ping":
        return { ok: {} };
      case "tools/list":
        return { ok: cacheable({ tools: await listed(ctx) }, ctx) };
      case "resources/list":
        return {
          ok: cacheable(
            {
              resources: index.mcp.resources.filter(
                (r) => ctx.profile !== "docs" || docsOnly(r.uri),
              ),
            },
            ctx,
          ),
        };
      case "resources/templates/list":
        return {
          ok: cacheable(
            {
              resourceTemplates: index.mcp.resource_templates.filter(
                (r) => ctx.profile !== "docs" || docsOnly(r.uriTemplate),
              ),
            },
            ctx,
          ),
        };
      case "prompts/list":
        return { ok: cacheable({ prompts: ctx.profile === "docs" ? [] : index.mcp.prompts }, ctx) };
      case "completion/complete":
        if (isObj(params.ref) && isObj(params.argument) && typeof params.argument.name === "string")
          return { ok: { completion: { values: [], total: 0, hasMore: false } } };
        break;
      case "tools/call":
        if (typeof params.name === "string") return toolsCall(params.name, params, ctx);
        break;
      case "resources/read":
        if (typeof params.uri === "string") return read(params.uri, ctx);
        break;
      case "prompts/get":
        if (typeof params.name === "string") {
          const p = index.mcp.prompts.find((x) => x.name === params.name);
          if (ctx.profile === "docs" || !p)
            return { error: [-32602, `no prompt ${JSON.stringify(params.name)}`] };
          return {
            ok: {
              description: p.description,
              messages: [
                { role: "user", content: { type: "text", text: String(p.description ?? p.name) } },
              ],
            },
          };
        }
        break;
      default:
        return { error: [-32601, `method not found: ${method}`] };
    }
    return { error: [-32602, `invalid params for ${method}`] };
  }

  async function read(uri: string, ctx: McpCtx): Promise<Out> {
    const m = /^ket:\/\/env\/([^/]+)\/flags$/.exec(uri);
    const call =
      uri === "ket://projects" && ctx.profile !== "docs"
        ? await engine.call("projects.list", {}, { actor: { kind: "member" } })
        : m && ctx.profile !== "docs"
          ? await engine.call("flags.list", { env_id: m[1] }, { actor: { kind: "member" } })
          : null;
    if (!call?.ok) return { error: [-32602, `resource not found: ${uri}`, { code: "not_found" }] };
    return {
      ok: {
        contents: [{ uri, mimeType: "application/json", text: canonical(call.output) }],
        ...(ctx.era === "legacy" ? {} : { ttlMs: 60_000, cacheScope: "private" }),
      },
    };
  }

  async function toolsCall(name: string, params: Obj, ctx: McpCtx): Promise<Out> {
    const t = tools.get(name);
    if (!t || !allowed(t, ctx)) return { error: [-32602, `unknown tool ${JSON.stringify(name)}`] };
    const args = params.arguments ?? {};
    if (!isObj(args)) return { error: [-32602, "arguments must be an object"] };
    if (ctx.actor === false)
      return { ok: toolResult(await engine.call(t.op, args, { actor: { kind: "public" } })) };
    const { confirmation_id: cid, ...rest } = args;
    if (cid !== undefined) return { ok: toolResult(await confirmed(t, rest, String(cid))) };
    const first = await engine.call(t.op, rest, { actor: { kind: "agent" } });
    if (first.ok || first.error.code !== "confirmation_required") return { ok: toolResult(first) };
    return { ok: toolResult({ ok: false, error: propose(t, rest, first.error) }) };
  }

  function propose(t: MockTool, args: Obj, gate: Problem): Problem {
    const c = (gate.details.confirm ?? {}) as Obj;
    const p: Proposal = {
      id: typeId("prp", now(), rand),
      tool: t.name,
      op: t.op,
      digest: canonical(args),
      status: "pending",
      expires_at: new Date(now() + PROPOSAL_MS).toISOString(),
    };
    proposals.set(p.id, p);
    const url = `${base}/approve/${p.id}`;
    return {
      ...gate,
      title: `${t.op} needs a human approval: ${url}`,
      details: {
        proposal_id: p.id,
        approve_url: url,
        policy: c.policy ?? "form",
        summary: summary(t, c, args),
        diff: { input: args, dry_run: {} },
        expires_at: p.expires_at,
        hint: `call ${t.name} again with confirmation_id once a member approved it`,
      },
    };
  }

  async function confirmed(t: MockTool, args: Obj, id: string): Promise<CallResult> {
    const p = proposals.get(id);
    const err = (code: string, title: string, details: Obj = {}): CallResult => {
      const { status = 409, cause, fix } = index.errors[code] ?? {};
      return {
        ok: false,
        error: { type: `urn:ket:error:${code}`, title, status, code, cause, fix, details },
      };
    };
    if (!p || p.tool !== t.name)
      return err("not_found", `no proposal ${JSON.stringify(id)} for this tool`);
    if (p.status === "pending")
      return err("approval_pending", `waiting for a member to approve ${p.id}`, {
        proposal_id: p.id,
        approve_url: `${base}/approve/${p.id}`,
        policy: "form",
      });
    if (p.status === "rejected")
      return err("rejected_by_user", "the change was not approved", { proposal_id: p.id });
    if (p.status === "used" || Date.parse(p.expires_at) < now())
      return err("conflict", "this approval was already used or has expired", {
        proposal_id: p.id,
      });
    if (p.digest !== canonical(args))
      return err("conflict", "the arguments differ from the approved call", { proposal_id: p.id });
    p.status = "used";
    return engine.call(t.op, args, { actor: { kind: "agent" }, confirmed: true });
  }

  function summary(t: MockTool, c: Obj, args: Obj): string {
    const verb =
      {
        write: "apply this change",
        destructive: "delete",
        egress: "send data out",
        irreversible: "make this irreversible change",
      }[t.risk] ?? "run this";
    const where = c.env_id
      ? "Development (development)"
      : c.project_id
        ? `project ${c.project_id}`
        : "the org";
    const lines = Object.keys(args)
      .filter((k) => k !== "dry_run")
      .sort()
      .map((k) =>
        `- ${k}: ${typeof args[k] === "string" ? args[k] : canonical(args[k])}`.replace(
          /[\p{Cc}\u2028\u2029]+/gu,
          " ",
        ),
      );
    return [`Ket: ${verb} in ${where}?`, `${t.op.replace(/\./g, "_")} (${t.risk})`, ...lines].join(
      "\n",
    );
  }

  /** One JSON-RPC message → the response, or null for a notification or a client response (HTTP 202). */
  async function handle(msg: unknown, ctx: McpCtx): Promise<Obj | null> {
    const m = isObj(msg) ? msg : {};
    if (typeof m.method === "string" && "id" in m) {
      const params = isObj(m.params) ? m.params : {};
      const out = await dispatch(m.method, params, ctx);
      if ("error" in out) return errorReply(m.id, ...out.error);
      return { jsonrpc: "2.0", id: m.id, result: envelope(out.ok, ctx) };
    }
    if (typeof m.method === "string") return null;
    if ("id" in m && ("result" in m || "error" in m)) return null;
    return errorReply(m.id ?? null, -32600, "not a JSON-RPC 2.0 request");
  }

  function envelope(result: Obj, ctx: McpCtx): Obj {
    if (ctx.era === "legacy") return result;
    return {
      resultType: "complete",
      ...result,
      _meta: { ...(isObj(result._meta) ? result._meta : {}), [SERVER_INFO_KEY]: serverInfo },
    };
  }

  return {
    handle,
    listed,
    /** the member's decision on a pending proposal, as Ket's approve page records it */
    decide(id: string, approve: boolean) {
      const p = proposals.get(id);
      if (p?.status === "pending") p.status = approve ? "approved" : "rejected";
      return p ?? null;
    },
    reset() {
      proposals = new Map();
    },
  };
}

export type Mcp = ReturnType<typeof createMcp>;

export function errorReply(id: unknown, code: number, message: string, data?: unknown): Obj {
  return {
    jsonrpc: "2.0",
    id: id ?? null,
    error: data === undefined ? { code, message } : { code, message, data },
  };
}

/** An Op result as a `tools/call` result (`Ket.MCP.tool_result/1`). */
export function toolResult(r: CallResult): Obj {
  if (r.ok) {
    const data = r.output;
    return {
      content: [{ type: "text", text: canonical(data) }],
      isError: false,
      ...(isObj(data) ? { structuredContent: data } : {}),
    };
  }
  const e = r.error;
  const data = {
    ...e.details,
    code: e.code,
    message: e.title,
    ...(e.cause && e.fix ? { cause: e.cause, fix: e.fix } : {}),
  };
  return {
    content: [{ type: "text", text: `${e.code}: ${e.title}\n${canonical(data)}` }],
    structuredContent: data,
    isError: true,
  };
}
