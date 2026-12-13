// The site's docs MCP (30 §10.1): stateless JSON-RPC over Streamable HTTP, JSON answers only, no session. Same
// protocol eras as `Ket.MCP` (2026-07-28 natively; 2025-11-25 / 2025-06-18 / 2025-03-26 through `initialize`) and
// the same tool names and result shapes as an instance's docs profile, so one remote client works against either.
// Pure: the route passes the request body and a source over the built data; tests pass a fixture source.
import { sitePath } from "../base.ts";
import type { OpDescribe } from "../content/mcp-data.ts";
import { runSearch, type SearchIndex } from "../content/search.ts";
import { SEARCH_KINDS, type SearchKind } from "../content/search-kinds.ts";
import type { NavItem, PageData, Site } from "../content/types.ts";
import { lookupSymbol } from "./script-api.ts";
import { cutSection } from "./sections.ts";

export const MODERN = "2026-07-28";
export const COMPAT = ["2025-11-25", "2025-06-18"];
// what a 2025 client means without an MCP-Protocol-Version header (2025-06-18 spec)
const LEGACY_DEFAULT = "2025-03-26";
export const SUPPORTED = [MODERN, ...COMPAT];
const PV = "io.modelcontextprotocol/protocolVersion";
const SERVER_INFO = "io.modelcontextprotocol/serverInfo";
const LIST_TTL = 300_000;

/** What the server reads; `version` null or absent is the served version. */
export interface McpSource {
  site(version?: string | null): Promise<Site | null>;
  page(path: string, version?: string | null): Promise<PageData | null>;
  search(version?: string | null): Promise<SearchIndex | null>;
  llms(file: string, version?: string | null): Promise<string | null>;
  ops(version?: string | null): Promise<Record<string, OpDescribe> | null>;
  script(version?: string | null): Promise<Record<string, unknown> | null>;
  /** `DOCS_PUBLIC_URL` without its trailing slash, "" for root-relative URLs */
  origin: string;
}

export type McpReply = { status: 200; body: unknown } | { status: 202 };

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

// -- tools ----------------------------------------------------------------------------------------------------------

const version = {
  type: "string",
  maxLength: 40,
  pattern: "^[\\w.-]+$",
  description: "docs version (`1.4`, `latest`); default the newest",
};
const annotations = (title: string) => ({
  title,
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: false,
});
const nullable = (type: string, extra: Obj = {}) => ({ type: [type, "null"], ...extra });

export const TOOLS = [
  {
    name: "docs_search",
    title: "Search the Ket docs",
    description:
      "Search the Ket docs.\n\nFull-text search over the docs site: guide sections and reference entries (Ops, MCP toolsets, script API, hooks, webhook events, env vars, bill.toml keys). Returns paths for `docs_read`. Use it before answering how-to questions about Ket.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["query"],
      properties: {
        query: { type: "string", minLength: 1, maxLength: 500, description: "search words" },
        limit: { type: "integer", minimum: 1, maximum: 20, description: "results (default 8)" },
        version,
        tab: { type: "string", maxLength: 100, description: "only this tab (`guides`)" },
        kind: { type: "string", enum: [...SEARCH_KINDS], description: "only this kind of entry" },
      },
    },
    outputSchema: {
      type: "object",
      properties: {
        results: nullable("array", {
          items: {
            type: ["object", "null"],
            properties: {
              path: nullable("string", { description: "pass to docs_read" }),
              section: nullable("string", { description: "heading anchor, pass to docs_read" }),
              title: nullable("string"),
              page: nullable("string"),
              kind: nullable("string"),
              snippet: nullable("string"),
              score: nullable("number"),
              url: nullable("string"),
            },
          },
        }),
      },
    },
    annotations: annotations("Search the Ket docs"),
  },
  {
    name: "docs_read",
    title: "Read a Ket docs page",
    description:
      "Read a Ket docs page.\n\nThe markdown of one page (a path from `docs_search`, `docs_sections` or `llms.txt`), or only the section under one heading.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["path"],
      properties: {
        path: {
          type: "string",
          minLength: 1,
          maxLength: 300,
          description: "page path, e.g. `guides/alerts` or `guides/alerts.md`",
        },
        section: {
          type: "string",
          maxLength: 200,
          description: "heading anchor (`set-one-up`) or text: only that section",
        },
        version,
      },
    },
    outputSchema: {
      type: "object",
      properties: {
        path: nullable("string"),
        title: nullable("string"),
        markdown: nullable("string"),
        url: nullable("string"),
      },
    },
    annotations: annotations("Read a Ket docs page"),
  },
  {
    name: "docs_sections",
    title: "List the Ket docs sections",
    description:
      "List the Ket docs sections.\n\nThe navigation tree under a tab or folder (the tabs when `path` is absent): path, title, description and children, two levels deep; `more` marks entries with deeper children.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      properties: {
        path: {
          type: "string",
          maxLength: 300,
          description: "a tab or folder path, e.g. `guides`",
        },
        version,
      },
    },
    outputSchema: {
      type: "object",
      properties: {
        path: nullable("string"),
        sections: nullable("array", { items: { type: ["object", "null"] } }),
      },
    },
    annotations: annotations("List the Ket docs sections"),
  },
  {
    name: "docs_script_api",
    title: "Look up a script API symbol",
    description:
      "Look up a script API symbol.\n\nOne symbol of `@ket/script-types` (the script runtime's typed API): its declaration and JSDoc.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["symbol"],
      properties: {
        symbol: {
          type: "string",
          maxLength: 200,
          pattern: "^[A-Za-z_$][A-Za-z0-9_$.]*$",
          description: "a type, function or member, e.g. `KetEvent` or `utils.kv`",
        },
        version,
      },
    },
    outputSchema: {
      type: "object",
      properties: {
        symbol: nullable("string"),
        declaration: nullable("string", { description: "the d.ts text with its JSDoc" }),
      },
    },
    annotations: annotations("Look up a script API symbol"),
  },
  {
    name: "ops_describe",
    title: "Describe a Ket tool",
    description:
      "Describe a Ket tool.\n\nThe full description, JSON Schema input and output, examples, risk, confirmation policy and permission of one Ket Op (by tool or op name), as a Ket instance's `ops_describe` answers it.",
    inputSchema: {
      type: "object",
      additionalProperties: false,
      required: ["name"],
      properties: {
        name: {
          type: "string",
          maxLength: 128,
          description: "tool name (`flags_list`) or op name (`flags.list`)",
        },
        version,
      },
    },
    outputSchema: {
      type: "object",
      properties: {
        name: nullable("string"),
        op: nullable("string"),
        title: nullable("string"),
        description: nullable("string"),
        input_schema: nullable("object"),
        output_schema: nullable("object"),
        examples: nullable("array", { items: { type: ["object", "null"] } }),
        risk: nullable("string"),
        confirm: nullable("string"),
        permission: nullable("string"),
        toolset: nullable("string"),
      },
    },
    annotations: annotations("Describe a Ket tool"),
  },
] as const;

const TOOL_NAMES = new Set<string>(TOOLS.map((t) => t.name));

/** The JSON Schema subset the tools use: object, string (length, pattern, enum), integer (range). Field → problem. */
export function validate(schema: Obj, value: Obj): Record<string, string> {
  const errors: Record<string, string> = {};
  const props = (schema.properties ?? {}) as Record<string, Obj>;
  for (const r of (schema.required ?? []) as string[])
    if (value[r] === undefined) errors[r] = "is required";
  for (const [k, v] of Object.entries(value)) {
    const p = props[k];
    if (!p) {
      if (schema.additionalProperties === false) errors[k] = "is not allowed";
      continue;
    }
    if (v === null || v === undefined) continue;
    if (p.type === "string") {
      if (typeof v !== "string") errors[k] = "must be a string";
      else if (typeof p.minLength === "number" && v.length < p.minLength)
        errors[k] = `at least ${p.minLength} characters`;
      else if (typeof p.maxLength === "number" && v.length > p.maxLength)
        errors[k] = `at most ${p.maxLength} characters`;
      else if (typeof p.pattern === "string" && !new RegExp(p.pattern).test(v))
        errors[k] = "has an invalid format";
      else if (Array.isArray(p.enum) && !p.enum.includes(v))
        errors[k] = `one of ${p.enum.join(", ")}`;
    } else if (p.type === "integer") {
      if (!Number.isInteger(v)) errors[k] = "must be an integer";
      else if (typeof p.minimum === "number" && (v as number) < p.minimum)
        errors[k] = `at least ${p.minimum}`;
      else if (typeof p.maximum === "number" && (v as number) > p.maximum)
        errors[k] = `at most ${p.maximum}`;
    }
  }
  return errors;
}

class ToolError extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly details: Obj = {},
  ) {
    super(message);
  }
}

const toolResult = (data: Obj) => ({
  content: [{ type: "text", text: JSON.stringify(data) }],
  isError: false,
  structuredContent: data,
});

const toolError = (e: ToolError) => {
  const data = { ...e.details, code: e.code, message: e.message };
  return {
    content: [{ type: "text", text: `${e.code}: ${e.message}\n${JSON.stringify(data)}` }],
    structuredContent: data,
    isError: true,
  };
};

const noVersion = (v: unknown) =>
  new ToolError("not_found", `no docs version ${JSON.stringify(v)}`, { version: v });

/** A page path from what a reader or model passes: `docs/guides/x.md`, `/guides/x`, `guides/README.md` → `guides/x`… */
export function normalizePath(raw: string): string {
  let p = raw
    .trim()
    .replace(/^\/+/, "")
    .replace(/^docs\//, "");
  p = p.replace(/#.*$/, "").replace(/\.md$/, "").replace(/\/+$/, "");
  if (p === "README" || p === "index") return "";
  return p.replace(/\/(README|index)$/, "");
}

async function resolvePage(src: McpSource, raw: string, v: string | null) {
  const site = await src.site(v);
  if (!site) throw noVersion(v);
  let path = normalizePath(raw);
  if (!Object.hasOwn(site.pages, path) && Object.hasOwn(site.aliases, path))
    path = site.aliases[path];
  const page = await src.page(path, v);
  if (!page) throw new ToolError("not_found", `no docs page ${JSON.stringify(raw)}`, { path: raw });
  return { site, page };
}

const urlOf = (src: McpSource, site: Site, path: string, anchor = "") =>
  src.origin + sitePath(site.base, path) + (anchor ? `#${anchor}` : "");

interface Section {
  path: string;
  title: string;
  description: string;
  children?: Section[];
  more?: boolean;
}

function sectionsOf(site: Site, items: NavItem[], depth: number): Section[] {
  return items.map((i) => {
    const s: Section = {
      path: i.path,
      title: i.title,
      description: site.pages[i.path]?.description ?? "",
    };
    if (i.children?.length) {
      if (depth < 2) s.children = sectionsOf(site, i.children, depth + 1);
      else s.more = true;
    } else if (i.more) s.more = true;
    return s;
  });
}

function findNav(items: NavItem[], path: string): NavItem | null {
  for (const i of items) {
    if (i.path === path) return i;
    const hit = findNav(i.children ?? [], path);
    if (hit) return hit;
  }
  return null;
}

async function callTool(name: string, args: Obj, src: McpSource): Promise<Obj> {
  const v = typeof args.version === "string" ? args.version : null;
  switch (name) {
    case "docs_search": {
      const [site, index] = await Promise.all([src.site(v), src.search(v)]);
      if (!site || !index) throw noVersion(v);
      const hits = runSearch(index, args.query as string, {
        tab: (args.tab as string) || null,
        kind: (args.kind as SearchKind) || null,
        limit: (args.limit as number) ?? 8,
      });
      return {
        results: hits.map((h) => ({
          path: h.path,
          section: h.anchor || null,
          title: h.title,
          page: h.page,
          kind: h.kind,
          snippet: h.snippet,
          score: h.score,
          url: urlOf(src, site, h.path, h.anchor),
        })),
      };
    }
    case "docs_read": {
      const raw = args.path as string;
      if (/^\/?(docs\/)?llms\.txt$/.test(raw.trim())) {
        const site = await src.site(v);
        const text = site ? await src.llms("llms.txt", v) : null;
        if (!site || text === null) throw noVersion(v);
        return {
          path: "llms.txt",
          title: "llms.txt",
          markdown: text,
          url: src.origin + sitePath(site.base, "llms.txt"),
        };
      }
      const { site, page } = await resolvePage(src, raw, v);
      const section = typeof args.section === "string" ? args.section.trim() : "";
      const cut = section ? cutSection(page.md, section) : { markdown: page.md, anchor: "" };
      if (!cut)
        throw new ToolError(
          "not_found",
          `no section ${JSON.stringify(section)} in ${page.path || "the home page"}`,
          {
            path: page.path,
            section,
          },
        );
      return {
        path: page.path,
        title: page.title,
        markdown: cut.markdown,
        url: urlOf(src, site, page.path, cut.anchor),
      };
    }
    case "docs_sections": {
      const site = await src.site(v);
      if (!site) throw noVersion(v);
      const raw = typeof args.path === "string" ? args.path : "";
      let path = normalizePath(raw);
      // a moved folder's old path lists the folder it moved to, as docs_read follows page aliases
      if (!Object.hasOwn(site.pages, path) && Object.hasOwn(site.aliases, path))
        path = site.aliases[path];
      if (!path) {
        const tabs = site.tabs.map((t) => ({
          path: t.path,
          title: t.title,
          description: t.description,
          children: sectionsOf(site, site.nav[t.path] ?? [], 1),
        }));
        return { path: "", sections: tabs };
      }
      const tab = site.tabs.find((t) => t.path === path);
      const items = tab
        ? (site.nav[path] ?? [])
        : (Object.values(site.nav)
            .map((n) => findNav(n, path))
            .find(Boolean)?.children ?? null);
      if (!items)
        throw new ToolError("not_found", `no docs section ${JSON.stringify(raw)}`, { path: raw });
      return { path, sections: sectionsOf(site, items, 0) };
    }
    case "docs_script_api": {
      const api = await src.script(v);
      if (!api) throw noVersion(v);
      const declaration = lookupSymbol(api, args.symbol as string);
      if (declaration === null)
        throw new ToolError("not_found", `no script API symbol ${JSON.stringify(args.symbol)}`, {
          symbol: args.symbol,
        });
      return { symbol: args.symbol, declaration };
    }
    default: {
      const ops = await src.ops(v);
      if (!ops) throw noVersion(v);
      const want = args.name as string;
      const own = (k: string) => (Object.hasOwn(ops, k) ? ops[k] : undefined);
      const hit =
        own(want) ?? Object.values(ops).find((o) => o.op === want) ?? own(want.replace(/\./g, "_"));
      if (!hit)
        throw new ToolError("not_found", `no tool named ${JSON.stringify(want)}`, { name: want });
      return hit as unknown as Obj;
    }
  }
}

// -- protocol -------------------------------------------------------------------------------------------------------

const errorReply = (id: unknown, code: number, message: string, data?: Obj) => ({
  jsonrpc: "2.0",
  id: id ?? null,
  error: data ? { code, message, data } : { code, message },
});

type Era = "modern" | "legacy";

function negotiate(
  msg: Obj,
  header: string | null,
): { era: Era; version: string } | { error: Obj } {
  const params = isObj(msg.params) ? msg.params : {};
  if (msg.method === "initialize") {
    const asked = params.protocolVersion;
    return {
      era: "legacy",
      version: typeof asked === "string" && COMPAT.includes(asked) ? asked : COMPAT[0],
    };
  }
  const meta = isObj(params._meta) ? params._meta[PV] : undefined;
  const v = typeof meta === "string" ? meta : header;
  if (!v) return { era: "legacy", version: LEGACY_DEFAULT };
  if (v === MODERN) return { era: "modern", version: MODERN };
  if (v === LEGACY_DEFAULT || COMPAT.includes(v)) return { era: "legacy", version: v };
  return {
    error: errorReply(msg.id, -32022, `unsupported protocol version ${JSON.stringify(v)}`, {
      supported: SUPPORTED,
      requested: v,
    }),
  };
}

const CAPABILITIES = {
  tools: { listChanged: false },
  resources: { subscribe: false, listChanged: false },
  completions: {},
};

const INSTRUCTIONS =
  "Ket docs: docs_search to find pages, docs_read to read one, docs_sections to browse the tree, docs_script_api for the script API, ops_describe for one API operation.";

const RESOURCES = [
  {
    uri: "ket://docs/llms.txt",
    name: "docs_index",
    title: "Docs index (llms.txt)",
    mimeType: "text/markdown",
    description: "Index of the docs; read pages as ket://docs/<path>",
  },
];
const TEMPLATES = [
  {
    uriTemplate: "ket://docs/{+path}",
    name: "docs",
    title: "Ket docs page",
    mimeType: "text/markdown",
    description: "Any docs page as markdown (paths from ket://docs/llms.txt)",
  },
];

type Dispatched = { ok: Obj } | { error: [number, string, Obj?] };

async function dispatch(
  method: string,
  params: Obj,
  era: Era,
  version: string,
  src: McpSource,
): Promise<Dispatched> {
  const site = await src.site();
  const serverInfo = { name: "ket-docs", title: "Ket docs", version: site?.version ?? "latest" };
  const list = (o: Obj) => (era === "modern" ? { ...o, ttlMs: LIST_TTL, cacheScope: "public" } : o);
  switch (method) {
    case "server/discover":
      return {
        ok: {
          supportedVersions: SUPPORTED,
          capabilities: CAPABILITIES,
          serverInfo,
          instructions: INSTRUCTIONS,
          ttlMs: LIST_TTL,
          cacheScope: "public",
        },
      };
    case "initialize":
      return {
        ok: {
          protocolVersion: version,
          capabilities: CAPABILITIES,
          serverInfo,
          instructions: INSTRUCTIONS,
        },
      };
    case "ping":
      return { ok: {} };
    case "tools/list":
      return { ok: list({ tools: TOOLS }) };
    case "tools/call": {
      const name = params.name;
      if (typeof name !== "string") return { error: [-32602, "invalid params for tools/call"] };
      if (!TOOL_NAMES.has(name)) return { error: [-32602, `unknown tool ${JSON.stringify(name)}`] };
      const args = params.arguments ?? {};
      if (!isObj(args)) return { error: [-32602, "arguments must be an object"] };
      const tool = TOOLS.find((t) => t.name === name) as (typeof TOOLS)[number];
      const problems = validate(tool.inputSchema as unknown as Obj, args);
      if (Object.keys(problems).length)
        return {
          ok: toolError(new ToolError("invalid_input", "invalid arguments", { errors: problems })),
        };
      try {
        return { ok: toolResult(await callTool(name, args, src)) };
      } catch (e) {
        if (e instanceof ToolError) return { ok: toolError(e) };
        throw e;
      }
    }
    case "resources/list":
      return { ok: list({ resources: RESOURCES }) };
    case "resources/templates/list":
      return { ok: list({ resourceTemplates: TEMPLATES }) };
    case "resources/read": {
      const uri = params.uri;
      if (typeof uri !== "string") return { error: [-32602, "invalid params for resources/read"] };
      const rest = uri.startsWith("ket://docs/") ? uri.slice("ket://docs/".length) : null;
      let text: string | null = null;
      if (rest !== null && /llms(-full)?\.txt$/.test(rest)) text = await src.llms(rest);
      else if (rest !== null && site) {
        let path = normalizePath(rest);
        if (!Object.hasOwn(site.pages, path) && Object.hasOwn(site.aliases, path))
          path = site.aliases[path];
        text = (await src.page(path))?.md ?? null;
      }
      if (text === null)
        return { error: [-32602, `no resource ${JSON.stringify(uri)}`, { code: "not_found" }] };
      const ttl = era === "modern" ? { ttlMs: 60_000, cacheScope: "public" } : {};
      return { ok: { contents: [{ uri, mimeType: "text/markdown", text }], ...ttl } };
    }
    case "prompts/list":
      return { ok: list({ prompts: [] }) };
    case "prompts/get":
      return { error: [-32602, `no prompt ${JSON.stringify(params.name)}`] };
    case "completion/complete": {
      const arg = isObj(params.argument) ? params.argument : {};
      if (!isObj(params.ref) || typeof arg.name !== "string")
        return { error: [-32602, "invalid params for completion/complete"] };
      const prefix = typeof arg.value === "string" ? normalizePath(arg.value) : "";
      const values =
        arg.name === "path" && site
          ? Object.keys(site.pages)
              .filter((p) => p !== "" && p.startsWith(prefix))
              .sort()
          : [];
      return {
        ok: {
          completion: {
            values: values.slice(0, 100),
            total: values.length,
            hasMore: values.length > 100,
          },
        },
      };
    }
    default:
      return { error: [-32601, `method not found: ${method}`] };
  }
}

/** Answers one JSON-RPC message. `header` is the `MCP-Protocol-Version` header. A notification or a client's
 * response is `202`; everything else a JSON-RPC answer. */
export async function handleMcp(
  msg: unknown,
  header: string | null,
  src: McpSource,
): Promise<McpReply> {
  if (!isObj(msg))
    return { status: 200, body: errorReply(null, -32600, "not a JSON-RPC 2.0 request") };
  const { method, id } = msg;
  if (typeof method !== "string") {
    if (id !== undefined && ("result" in msg || "error" in msg)) return { status: 202 };
    return { status: 200, body: errorReply(id, -32600, "not a JSON-RPC 2.0 request") };
  }
  if (id === undefined) return { status: 202 };
  const n = negotiate(msg, header);
  if ("error" in n) return { status: 200, body: n.error };
  const params = isObj(msg.params) ? msg.params : {};
  const r = await dispatch(method, params, n.era, n.version, src);
  if ("error" in r) return { status: 200, body: errorReply(id, ...r.error) };
  let result = r.ok;
  if (n.era === "modern") {
    const site = await src.site();
    const meta = isObj(result._meta) ? result._meta : {};
    result = {
      ...result,
      resultType: "complete",
      _meta: {
        ...meta,
        [SERVER_INFO]: { name: "ket-docs", title: "Ket docs", version: site?.version ?? "latest" },
      },
    };
  }
  return { status: 200, body: { jsonrpc: "2.0", id, result } };
}
