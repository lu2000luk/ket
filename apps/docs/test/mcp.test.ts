// The site's docs MCP, llms files and AI buttons' helpers (30 §10, #605) against the fixture site.
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { type Built, buildSite } from "../app/content/build.ts";
import { buildLlms } from "../app/content/llms.ts";
import { opsDescribe } from "../app/content/mcp-data.ts";
import { buildIndex, loadIndex } from "../app/content/search.ts";
import type { PageData, Site } from "../app/content/types.ts";
import { openInPrompt, readOpenIn, readPublic } from "../app/features.ts";
import { clientKey, limiter } from "../app/mcp/rate.ts";
import { cutSection, githubSlug } from "../app/mcp/sections.ts";
import { handleMcp, type McpSource, MODERN, normalizePath, validate } from "../app/mcp/server.ts";

// biome-ignore lint/suspicious/noExplicitAny: JSON-RPC answers are read loosely in assertions
type Json = any;

const repoRoot = join(import.meta.dirname, "fixtures", "site");
let cached: Promise<Built> | null = null;
const built = () => {
  cached ??= buildSite({
    repoRoot,
    openapi: join(repoRoot, "openapi.json"),
    hooks: join(repoRoot, "hooks.json"),
    publicUrl: "https://docs.example.com",
  });
  return cached;
};

const SCRIPT = {
  globals: [
    {
      name: "utils",
      kind: "const",
      type: "Ket.Utils",
      signature: "utils: Ket.Utils",
      doc: "Helpers.",
    },
    {
      name: "hook",
      kind: "function",
      type: "Ket.HookDef<C, R>",
      signature: "function hook<C, R>(o: Ket.HookOptions<C>): Ket.HookDef<C, R>",
      doc: "",
    },
  ],
  interfaces: {
    Utils: {
      doc: "Utilities.",
      extends: ["Base"],
      members: [
        { name: "kv", kind: "property", type: "Ket.Kv", signature: "kv: Kv", doc: "The KV store." },
      ],
    },
    Base: {
      doc: "",
      extends: [],
      members: [
        { name: "now", kind: "method", type: "number", signature: "now(): number", doc: "" },
      ],
    },
    Kv: {
      doc: "",
      extends: [],
      members: [
        {
          name: "get",
          kind: "method",
          type: "Promise<string>",
          signature: "get(key: string): Promise<string>",
          doc: "Reads.",
        },
      ],
    },
  },
  sections: [
    {
      slug: "json",
      title: "JSON",
      decls: [{ name: "JsonValue", doc: "Any JSON.", code: "type JsonValue = unknown;" }],
    },
  ],
};

const OPS = opsDescribe({
  tools: new Map([
    [
      "flags_list",
      {
        name: "flags_list",
        title: "List flags",
        description: "List flags.",
        inputSchema: { type: "object", properties: {} },
        outputSchema: { type: "object" },
        _meta: {
          "io.ket/op": "flags.list",
          "io.ket/risk": "read",
          "io.ket/permission": "flags:read",
          "io.ket/toolset": "flags",
        },
      },
    ],
  ]),
  ops: new Map([
    [
      "flags.list",
      {
        id: "flags.list",
        tag: "flags",
        method: "GET",
        path: "/x",
        op: {
          "x-ket-examples": [{ input: { env_id: "env_1" }, note: "all" }],
          "x-ket-confirm": "never",
        },
      },
    ],
  ]),
});

async function source(): Promise<McpSource> {
  const b = await built();
  const index = loadIndex(buildIndex(b.search));
  const pages = new Map(b.pages.map((p) => [p.path, p]));
  const known = (v?: string | null) => !v || v === "latest";
  return {
    site: async (v) => (known(v) ? b.site : null),
    page: async (p, v) => (known(v) ? (pages.get(p) ?? null) : null),
    search: async (v) => (known(v) ? index : null),
    llms: async (f, v) => (known(v) ? (b.llms[f] ?? null) : null),
    ops: async (v) => (known(v) ? OPS : null),
    script: async (v) => (known(v) ? SCRIPT : null),
    origin: "https://docs.example.com",
  };
}

let id = 0;
async function rpc(method: string, params: Record<string, unknown> = {}, modern = true) {
  const meta = modern ? { _meta: { "io.modelcontextprotocol/protocolVersion": MODERN } } : {};
  const r = await handleMcp(
    { jsonrpc: "2.0", id: ++id, method, params: { ...params, ...meta } },
    null,
    await source(),
  );
  if (r.status !== 200) throw new Error("no body");
  return r.body as {
    result?: Record<string, Json>;
    error?: { code: number; message: string; data?: Json };
  };
}
const call = async (name: string, args: Record<string, unknown>, modern = true) =>
  (await rpc("tools/call", { name, arguments: args }, modern)).result as Record<string, Json>;

describe("protocol", () => {
  it("initialize (compat) answers the asked version; server/discover lists the supported ones", async () => {
    const init = await handleMcp(
      {
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: { protocolVersion: "2025-06-18", capabilities: {} },
      },
      null,
      await source(),
    );
    const r = (init as { body: { result: Record<string, Json> } }).body.result;
    expect(r.protocolVersion).toBe("2025-06-18");
    expect(r.serverInfo.name).toBe("ket-docs");
    expect(r.capabilities.tools).toEqual({ listChanged: false });
    expect(r.resultType).toBeUndefined();

    const d = (await rpc("server/discover")).result as Record<string, Json>;
    expect(d.supportedVersions).toEqual(["2026-07-28", "2025-11-25", "2025-06-18"]);
    expect(d.resultType).toBe("complete");
    expect(d._meta["io.modelcontextprotocol/serverInfo"].name).toBe("ket-docs");
  });

  it("refuses unknown versions, methods and non-requests like Ket.MCP; notifications are 202", async () => {
    const src = await source();
    const bad = await handleMcp({ jsonrpc: "2.0", id: 1, method: "ping" }, "1999-01-01", src);
    expect((bad as { body: Json }).body.error.code).toBe(-32022);
    expect((await rpc("tasks/list")).error).toEqual({
      code: -32601,
      message: "method not found: tasks/list",
    });
    expect(((await handleMcp({ id: 9 }, null, src)) as { body: Json }).body.error.code).toBe(
      -32600,
    );
    expect(
      await handleMcp({ jsonrpc: "2.0", method: "notifications/initialized" }, null, src),
    ).toEqual({ status: 202 });
    expect((await rpc("tools/call", { name: "nope", arguments: {} })).error?.message).toBe(
      'unknown tool "nope"',
    );
    expect((await rpc("tools/call", { name: "docs_search", arguments: [] })).error?.message).toBe(
      "arguments must be an object",
    );
    expect((await rpc("ping", {}, false)).result).toEqual({});
  });

  it("lists the five tools with object schemas, the docs resources and no prompts", async () => {
    const tools = (await rpc("tools/list")).result?.tools as {
      name: string;
      inputSchema: { type: string };
    }[];
    expect(tools.map((t) => t.name).sort()).toEqual([
      "docs_read",
      "docs_script_api",
      "docs_search",
      "docs_sections",
      "ops_describe",
    ]);
    for (const t of tools) expect(t.inputSchema.type).toBe("object");
    expect((await rpc("resources/list")).result?.resources[0].uri).toBe("ket://docs/llms.txt");
    expect((await rpc("resources/templates/list")).result?.resourceTemplates[0].uriTemplate).toBe(
      "ket://docs/{+path}",
    );
    expect((await rpc("prompts/list")).result?.prompts).toEqual([]);
  });
});

describe("tools", () => {
  it("docs_search finds a section with its URL; filters by kind; validates arguments", async () => {
    const r = await call("docs_search", { query: "tip section" });
    expect(r.isError).toBe(false);
    const hit = r.structuredContent.results[0];
    expect(hit).toMatchObject({ path: "guides/callouts", section: "tip-section" });
    expect(hit.url).toBe("https://docs.example.com/docs/guides/callouts#tip-section");
    const bad = await call("docs_search", { query: "", limit: 99, extra: 1 });
    expect(bad.isError).toBe(true);
    expect(bad.structuredContent.code).toBe("invalid_input");
    expect(Object.keys(bad.structuredContent.errors).sort()).toEqual(["extra", "limit", "query"]);
    const old = await call("docs_search", { query: "docker", version: "0.9" });
    expect(old.structuredContent.code).toBe("not_found");
  });

  it("docs_read takes site paths, file paths and aliases, and cuts one section", async () => {
    for (const path of [
      "guides/install",
      "guides/install.md",
      "docs/guides/install.md",
      "guides/setup",
    ]) {
      const r = await call("docs_read", { path });
      expect(r.structuredContent.path, path).toBe("guides/install");
      expect(r.structuredContent.markdown).toMatch(/^# Install Ket/);
    }
    const part = await call("docs_read", { path: "guides/callouts", section: "tip-section" });
    expect(part.structuredContent.markdown).toMatch(/^## Tip section\n/);
    expect(part.structuredContent.markdown).toContain("### Deeper `code` heading");
    expect(part.structuredContent.url).toBe(
      "https://docs.example.com/docs/guides/callouts#tip-section",
    );
    expect((await call("docs_read", { path: "guides/callouts", section: "Nope" })).isError).toBe(
      true,
    );
    expect((await call("docs_read", { path: "llms.txt" })).structuredContent.markdown).toMatch(
      /^# /,
    );
    expect((await call("docs_read", { path: "no/page" })).structuredContent.code).toBe("not_found");
  });

  it("docs_sections returns the tabs, then one tab's tree", async () => {
    const root = await call("docs_sections", {});
    expect(root.structuredContent.sections.map((s: { path: string }) => s.path)).toEqual([
      "guides",
      "reference",
    ]);
    const guides = await call("docs_sections", { path: "guides" });
    const hosting = guides.structuredContent.sections.find(
      (s: { path: string }) => s.path === "guides/hosting",
    );
    expect(hosting.children.map((c: { path: string }) => c.path)).toEqual([
      "guides/hosting/docker",
    ]);
    expect(guides.structuredContent.sections[0].description).toBeTypeOf("string");
    expect((await call("docs_sections", { path: "nope" })).isError).toBe(true);
    // a moved folder's old path (its README's alias) lists the folder it moved to
    const moved = await call("docs_sections", { path: "guides/servers" });
    expect(moved.structuredContent.path).toBe("guides/hosting");
    expect(moved.structuredContent.sections.map((c: { path: string }) => c.path)).toEqual([
      "guides/hosting/docker",
    ]);
  });

  it("docs_script_api and ops_describe", async () => {
    const decl = async (symbol: string) =>
      (await call("docs_script_api", { symbol })).structuredContent.declaration as string;
    expect(await decl("utils")).toBe("/**\n * Helpers.\n */\ndeclare const utils: Ket.Utils;");
    expect(await decl("utils.kv.get")).toBe(
      "/**\n * Reads.\n */\nget(key: string): Promise<string>;",
    );
    expect(await decl("Utils.now")).toBe("now(): number;");
    expect(await decl("Utils")).toContain(
      "interface Utils extends Base {\n  /**\n   * The KV store.\n   */\n  kv: Kv;\n}",
    );
    expect(await decl("JsonValue")).toContain("type JsonValue");
    expect(await decl("get")).toContain("get(key");
    expect((await call("docs_script_api", { symbol: "nothing" })).isError).toBe(true);
    for (const name of ["flags_list", "flags.list"]) {
      const d = (await call("ops_describe", { name })).structuredContent;
      expect(d).toMatchObject({
        name: "flags_list",
        op: "flags.list",
        confirm: "never",
        risk: "read",
      });
      expect(d.examples).toEqual([{ input: { env_id: "env_1" }, note: "all" }]);
    }
    for (const name of ["constructor", "toString", "__proto__", "hasOwnProperty"])
      expect((await call("ops_describe", { name })).isError).toBe(true);
  });

  it("resources/read and completion", async () => {
    const page = await rpc("resources/read", { uri: "ket://docs/guides/install.md" });
    expect(page.result?.contents[0].text).toMatch(/^# Install Ket/);
    expect((await rpc("resources/read", { uri: "ket://docs/nope" })).error?.code).toBe(-32602);
    const c = await rpc("completion/complete", {
      ref: { type: "ref/resource", uri: "ket://docs/{+path}" },
      argument: { name: "path", value: "guides/ho" },
    });
    expect(c.result?.completion.values).toEqual(["guides/hosting", "guides/hosting/docker"]);
  });
});

describe("llms files", () => {
  it("lists prose per tab, generated references under Optional, one full file per tab", async () => {
    const b = await built();
    const llms = b.llms["llms.txt"];
    expect(llms).toMatch(/^# Fixture docs\n\n> /);
    expect(llms).toContain("## Guides\n");
    expect(llms).toContain("- [Install Ket](https://docs.example.com/docs/guides/install.md)");
    expect(llms).toMatch(
      /## Optional\n\n- \[REST API\]\(https:\/\/docs\.example\.com\/docs\/reference\/api\.md\)/,
    );
    expect(b.llms["llms-full.txt"]).toContain(
      "<!-- source: https://docs.example.com/docs/guides/install.md -->",
    );
    expect(b.llms["llms-full.txt"]).not.toContain("# REST API");
    expect(b.llms["guides/llms-full.txt"]).toContain("# Docker");
    expect(b.site.llms).toEqual(Object.keys(b.llms));
  });

  it("puts Op pages only in their tag's file", () => {
    const page = (
      path: string,
      generated: boolean,
      tab: string | null = "reference",
    ): PageData => ({
      path,
      file: `${path}.md`,
      title: path.split("/").pop() ?? "",
      description: "",
      tab,
      generated,
      hidden: false,
      html: "",
      toc: [],
      md: `# ${path}\n`,
      source: { path: `docs/${path}.md` },
    });
    const pages = [
      page("", false, null),
      page("reference", false),
      page("reference/api/flags/flags.list", true),
    ];
    const site: Site = {
      version: "latest",
      label: "",
      prefix: "",
      ref: "HEAD",
      base: "/",
      tabs: [{ title: "Reference", path: "reference", description: "" }],
      nav: {},
      order: { reference: ["reference", "reference/api/flags/flags.list"] },
      pages: {},
      aliases: {},
    };
    const out = buildLlms(site, pages, "");
    expect(Object.keys(out).sort()).toEqual([
      "llms-full.txt",
      "llms.txt",
      "reference/api/flags/llms-full.txt",
      "reference/llms-full.txt",
    ]);
    expect(out["llms.txt"]).toContain(
      "- [API: flags](/reference/api/flags/llms-full.txt): the 1 Op of flags, REST and MCP",
    );
    expect(out["reference/api/flags/llms-full.txt"]).toContain("# reference/api/flags/flags.list");
    expect(out["llms-full.txt"]).not.toContain("flags.list");
  });
});

describe("helpers", () => {
  it("validates the schema subset", () => {
    const schema = {
      type: "object",
      additionalProperties: false,
      required: ["a"],
      properties: {
        a: { type: "string", pattern: "^x" },
        n: { type: "integer", minimum: 1 },
        k: { type: "string", enum: ["p"] },
      },
    };
    expect(validate(schema, { a: "xy", n: 2, k: "p" })).toEqual({});
    expect(validate(schema, { a: "y", n: 1.5, k: "q", z: 1 })).toEqual({
      a: "has an invalid format",
      n: "must be an integer",
      k: "one of p",
      z: "is not allowed",
    });
  });

  it("normalizes paths and slugs like GitHub", () => {
    expect(normalizePath("/docs/guides/README.md")).toBe("guides");
    expect(normalizePath("guides/x.md#a")).toBe("guides/x");
    expect(githubSlug("Deeper code heading: `x` & y!")).toBe("deeper-code-heading-x--y");
    const md = "# T\n\n## A\n\n```\n## not a heading\n```\n\n## A\n\nsecond\n";
    expect(cutSection(md, "a-1")?.markdown).toBe("## A\n\nsecond\n");
    expect(cutSection(md, "a")?.markdown).toContain("## not a heading");
  });

  it("limits each client to its rate", () => {
    let t = 0;
    const allow = limiter(2, 2, () => t);
    expect([allow("a"), allow("a"), allow("a"), allow("b")]).toEqual([true, true, false, true]);
    t = 500;
    expect(allow("a")).toBe(true);
    expect(allow("a")).toBe(false);
    expect(clientKey(new Headers({ "x-forwarded-for": "1.1.1.1, 10.0.0.2" }))).toBe("10.0.0.2");
    expect(clientKey(new Headers())).toBe("direct");
    const h = new Headers({ "x-forwarded-for": "6.6.6.6, 1.1.1.1, 10.0.0.2" });
    expect(clientKey(h, 2)).toBe("1.1.1.1");
    expect(clientKey(h, 0)).toBe("direct");
    expect(clientKey(new Headers({ "x-forwarded-for": "10.0.0.2" }), 2)).toBe("direct");
  });

  it("caps the bucket map when clients rotate keys", () => {
    const allow = limiter(1, 1, () => 0);
    for (let i = 0; i < 10_050; i++) allow(`k${i}`);
    expect(allow("k0")).toBe(true); // the oldest key was dropped, so it starts with a full bucket
    expect(allow("k10049")).toBe(false);
  });

  it("reads DOCS_OPEN_IN and DOCS_PUBLIC; builds the open-in prompt", () => {
    expect(readOpenIn(undefined).map((t) => t.name)).toEqual(["ChatGPT", "Claude"]);
    expect(
      readOpenIn("claude, perplexity, nope, Mine=https://ai.example/?q=, Bad=http://x"),
    ).toEqual([
      { name: "Claude", url: "https://claude.ai/new?q=" },
      { name: "Perplexity", url: "https://www.perplexity.ai/search/new?q=" },
      { name: "Mine", url: "https://ai.example/?q=" },
    ]);
    expect(readPublic({})).toBe(false);
    expect(readPublic({ DOCS_TARGET: "cloudflare" })).toBe(true);
    expect(readPublic({ DOCS_TARGET: "cloudflare", DOCS_PUBLIC: "off" })).toBe(false);
    expect(openInPrompt("https://d/x.md", "X", true)).toBe(
      "Read https://d/x.md so I can ask questions about it.",
    );
    expect(openInPrompt("https://d/x.md", "X", false)).toContain('"X"');
  });
});
