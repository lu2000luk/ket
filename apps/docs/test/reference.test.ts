import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { makeHighlighter } from "../app/content/highlight.ts";
import type { RenderEnv } from "../app/content/markdown.ts";
import {
  curl,
  fieldList,
  hookExample,
  inline,
  type RefData,
  refKind,
  renderReference,
  stripPlanRefs,
} from "../app/content/reference.ts";
// @ts-expect-error: a plain ESM script without types
import { coverage } from "../scripts/check-coverage.mjs";

let env: RenderEnv;
beforeAll(async () => {
  env = {
    base: "/docs",
    pages: new Set(),
    exists: () => true,
    isDir: () => false,
    repoUrl: null,
    ref: "HEAD",
    highlighter: await makeHighlighter(["json", "ts", "bash"]),
  };
});

const schemas = {
  Flag: {
    type: "object",
    required: ["key"],
    properties: {
      key: { type: "string", description: "the `key`", maxLength: 100 },
      kind: { type: "string", enum: ["boolean", "enum"], default: "boolean" },
      parent: { $ref: "#/components/schemas/Flag" },
    },
  },
};

const op = {
  operationId: "flags.create",
  tags: ["flags"],
  summary: "Create a flag",
  description: "Creates a **flag**.",
  parameters: [{ name: "project_id", in: "path", required: true, schema: { type: "string" } }],
  requestBody: {
    content: {
      "application/json": {
        schema: {
          type: "object",
          required: ["key"],
          properties: {
            key: { type: "string", description: "flag key" },
            tags: { type: "array", items: { type: "string" }, maxItems: 5 },
          },
        },
      },
    },
  },
  responses: {
    "200": {
      content: {
        "application/json": {
          schema: { $ref: "#/components/schemas/Flag" },
          examples: { example1: { value: { key: "new-checkout" } } },
        },
      },
    },
  },
  "x-ket-permission": "flags:write",
  "x-ket-risk": "write",
  "x-ket-scope": "project",
  "x-ket-errors": ["conflict", "not_found"],
  "x-ket-examples": [
    { input: { project_id: "prj_1", key: "new-checkout" }, note: "a boolean flag" },
  ],
};

const tool = {
  name: "flags_create",
  title: "Create a flag",
  description: "Create a flag. …",
  inputSchema: {
    type: "object",
    required: ["key"],
    properties: { key: { type: ["string", "null"], description: "flag key" } },
  },
  annotations: { idempotentHint: true },
  _meta: {
    "io.ket/op": "flags.create",
    "io.ket/toolset": "flags",
    "io.ket/risk": "write",
    "io.ket/permission": "flags:write",
  },
};

const data: RefData = {
  schemas,
  ops: new Map([
    [
      "flags.create",
      {
        id: "flags.create",
        tag: "flags",
        method: "POST",
        path: "/api/v1/projects/{project_id}/flags",
        op,
      },
    ],
  ]),
  tools: new Map([["flags_create", tool]]),
  toolOf: new Map([["flags.create", tool]]),
  hooks: [
    {
      id: "users.created",
      api: "users.created",
      fires: "when a user is first seen",
      call_site: "users",
      ctx_schema: "UserCtx",
      tier: "v1",
      sync: {
        default_timeout_ms: 5000,
        max_timeout_ms: 30000,
        fail_mode: "log",
        waits_before: "the next event",
        effects_allowed: ["crash.add_tags"],
      },
      ops_allowed: { sync: ["flags.list"] },
    },
    {
      id: "jobs.run",
      api: "jobs.job(name).run",
      fires: "on a job",
      call_site: "jobs",
      ctx_schema: "JobCtx",
      always_durable: true,
      keyed: true,
      sync: {},
    },
  ],
  script: {
    interfaces: {
      Base: { doc: "", extends: [], members: [{ name: "env", type: "string", doc: "the env id" }] },
      UserCtx: {
        doc: "",
        extends: ["Base"],
        members: [{ name: "user", type: "HookUser", doc: "" }],
      },
    },
    hooks: { "users.created": { source: "docs/x.md", code: "users.created = async (ctx) => {};" } },
    globals: [
      {
        name: "utils",
        kind: "const",
        type: "Ket.Utils",
        page: "utils.md#utils",
        doc: "",
        signature: "utils: Ket.Utils",
        examples: [{ source: "examples/a.ts", code: "utils.today()" }],
        members: [
          { name: "now", kind: "method", signature: "now(): EpochMs", doc: "coarse", examples: [] },
          {
            name: "today",
            kind: "method",
            signature: "today(): EpochMs",
            doc: "",
            examples: [{ source: "b.ts", code: "utils.today()" }],
          },
        ],
      },
    ],
  },
  webhooks: {
    events: [
      {
        type: "flag.changed",
        scope: "environment",
        subscribable: true,
        description: "A flag changed.",
        example: { flag_key: "x" },
        schema: { type: "object", properties: { flag_key: { type: "string" } } },
      },
    ],
  },
  errors: new Map([["conflict", { status: 409, meaning: "It conflicts." }]]),
  config: [
    {
      name: "KET_SECRET_KEY_BASE",
      group: "Required",
      type: "secret",
      required: true,
      secret: true,
      default: null,
      meaning: "64+ bytes (01 §13)",
      values: null,
    },
    {
      name: "KET_ANALYTICS_DB",
      group: "Analytics database",
      type: "enum",
      required: false,
      default: "clickhouse",
      setting: "restart",
      meaning: "the backend",
      values: ["clickhouse", "duckdb"],
    },
  ],
};

describe("reference page kinds", () => {
  it("maps generated files to kinds", () => {
    expect(refKind("reference/api/flags/flags.list.md")).toBe("op");
    expect(refKind("reference/api/flags/README.md")).toBeNull();
    expect(refKind("reference/mcp/flags.md")).toBe("toolset");
    expect(refKind("reference/mcp/README.md")).toBeNull();
    expect(refKind("reference/hooks.md")).toBe("hooks");
    expect(refKind("reference/webhook-events.md")).toBe("webhooks");
    expect(refKind("reference/scripts/globals.md")).toBe("scripts");
    expect(refKind("reference/env-vars.md")).toBe("env");
    expect(refKind("reference/bill-toml.md")).toBe("bill");
    expect(refKind("reference/errors.md")).toBeNull();
  });

  it("an Op page: endpoint, fact badges, field lists with deep-link ids, errors, examples with cURL", async () => {
    const page = await renderReference("op", "reference/api/flags/flags.create.md", "", data, env);
    if (!page) throw new Error("no page");
    const { html, toc, anchors } = page;
    expect(html).toContain(
      '<span class="method method-post">POST</span><code>/api/v1/projects/{project_id}/flags</code>',
    );
    expect(html).toContain('href="/docs/reference/permissions#flags-write"');
    expect(html).toContain('href="/docs/reference/mcp/flags#flags_create"');
    expect(html).toContain("<p>Creates a <strong>flag</strong>.</p>");
    expect(anchors).toEqual(
      expect.arrayContaining([
        "path.project_id",
        "body.key",
        "body.tags",
        "response.key",
        "response.parent.key",
      ]),
    );
    expect(html).toMatch(/id="body\.key".*field-required/);
    expect(html).toContain("max items 5");
    expect(html).toContain('<div class="field-enum"><code>boolean</code><code>enum</code></div>');
    expect(html).toContain("Default <code>&quot;boolean&quot;</code>");
    // a recursive $ref expands once, then stops
    expect(anchors).toContain("response.parent.parent");
    expect(anchors).not.toContain("response.parent.parent.key");
    expect(html).toContain('href="/docs/reference/errors#conflict"');
    expect(html).toContain("<td>409</td>");
    expect(toc.map((t) => t.id)).toEqual([
      "parameters",
      "path-parameters",
      "body",
      "response",
      "errors",
      "example",
    ]);
    expect(html).toContain('role="tab"');
    expect(html).toContain("cURL");
  });

  it("a toolset page: one section per tool with its arguments and a tools/call example", async () => {
    const page = await renderReference(
      "toolset",
      "reference/mcp/flags.md",
      "# MCP tools: flags\n",
      data,
      env,
    );
    expect(page?.toc).toEqual([{ id: "flags_create", title: "flags_create", depth: 2 }]);
    expect(page?.html).toContain("flags_create.arguments.key");
    expect(page?.html).toContain("string | null");
    expect(page?.html).toContain("idempotent");
    expect(page?.html).toContain('href="/docs/reference/api/flags/flags.create"');
    expect(page?.html).toContain("tools/call");
  });

  it("the hook page keeps the prose, drops the summary table and adds each hook with its ctx fields, inherited ones and an example", async () => {
    const page = await renderReference(
      "hooks",
      "reference/hooks.md",
      "# Hook reference\n\nintro\n\n| Hook id |\n|---|\n| `users.created` |\n",
      data,
      env,
    );
    const html = page?.html ?? "";
    expect(html).toContain("<p>intro</p>");
    expect(html).not.toContain("<table");
    expect(html).toContain('id="users.created.ctx.user"');
    expect(html).toContain("1 from <code>Base</code>");
    expect(html).toContain("5 s / 30 s");
    expect(html).toContain("1 Ops allowed");
    expect(html).toContain("docs/x.md");
    expect(html).toContain("always durable");
    expect(html).toContain("waits before the next event");
    // the runner's slot follows each hook's example (30 §8.6)
    expect(html).toMatch(/<\/figure>\s*<div class="tryit"[^>]* data-hook="users.created">/);
    // the API chip only where the path differs from the id
    expect(html).not.toContain(">users.created</span>");
    expect(html).toContain(">jobs.job(name).run</span>");
  });

  it("the env var page: the markdown's prose and groups, each table replaced by field rows", async () => {
    const md =
      "# Environment variables\n\nIntro.\n\n## Required\n\n| Variable |\n|---|\n| `KET_SECRET_KEY_BASE` |\n\n## Analytics database\n\n| Variable |\n|---|\n| `KET_ANALYTICS_DB` |\n";
    expect(refKind("reference/env-vars.md")).toBe("env");
    const page = await renderReference("env", "reference/env-vars.md", md, data, env);
    const html = page?.html ?? "";
    expect(html).not.toContain("<table");
    expect(page?.toc.map((t) => t.id)).toEqual(["required", "analytics-database"]);
    expect(page?.anchors).toContain("ket_analytics_db");
    expect(html.indexOf('id="ket_secret_key_base"')).toBeLessThan(
      html.indexOf('id="analytics-database"'),
    );
    expect(html).toContain("64+ bytes</div>");
    expect(html).toContain("Default <code>clickhouse</code> · setting, restart");
    expect(html).toContain("<code>duckdb</code>");
  });

  it("the webhook page replaces the markdown's examples with typed payloads", async () => {
    const md =
      "# Webhook event reference\n\nIntro.\n\n## Org events\n\nx\n\n## Examples (`data.object`)\n\n### `flag.changed`\n";
    const page = await renderReference("webhooks", "reference/webhook-events.md", md, data, env);
    expect(page?.html).not.toContain("Examples");
    expect(page?.toc.map((t) => t.id)).toEqual(["org-events", "events", "flag.changed"]);
    expect(page?.html).toContain('id="flag.changed.data.object.flag_key"');
    expect(page?.html).toMatch(/<\/figure>\s*<div class="tryit"[^>]* data-webhook="flag.changed">/);
  });

  it("the env vars and bill.toml pages get their validator: after the intro, after the example", async () => {
    const envPage = await renderReference(
      "env",
      "reference/env-vars.md",
      "# Environment variables\n\nIntro.\n\n## Required\n\nx\n",
      data,
      env,
    );
    expect(envPage?.html).toMatch(
      /<p>Intro.<\/p>\s*<div class="tryit"[^>]* data-env=""[^>]*>[\s\S]*<h2/,
    );
    const bill = await renderReference(
      "bill",
      "reference/bill-toml.md",
      "# bill\n\nIntro.\n\n```toml\nschema = 1\n```\n\n## Top level\n",
      data,
      env,
    );
    expect(bill?.html).toMatch(/<\/figure>\s*<div class="tryit"[^>]* data-bill=""/);
    expect(bill?.toc.map((t) => t.id)).toEqual(["top-level"]);
  });

  it("the script globals page: signature, type link, members with deep-link ids and examples", async () => {
    const md =
      "# Script API: globals\n\nAmbient.\n\n### `utils`\n\n```ts\nconst utils: Ket.Utils;\n```\n";
    const page = await renderReference("scripts", "reference/scripts/globals.md", md, data, env);
    const html = page?.html ?? "";
    expect(page?.toc.map((t) => t.id)).toEqual(["utils"]);
    expect(html).toContain('href="/docs/reference/scripts/utils#utils"');
    expect(html).toContain('id="utils.now"');
    expect(html).toContain("<summary>Example</summary>");
    expect(html).toContain("examples/a.ts");
    expect(html).toContain('data-script="utils"');
  });

  it("hook examples: the one found in the sources, else the assignment the hook registers", () => {
    expect(hookExample(data.hooks[0], data.script).source).toBe("docs/x.md");
    expect(hookExample(data.hooks[1], data.script)).toEqual({
      code: 'jobs.job("name").run = async (ctx) => {\n  // ctx: Ket.JobCtx\n};',
      source: null,
    });
  });

  it("cURL from an example: path params substituted, GET input as query, others as a JSON body", () => {
    const entry = data.ops.get("flags.create");
    if (!entry) throw new Error("no op");
    expect(curl(entry, { project_id: "prj_1", key: "a'b" })).toBe(
      `curl -X POST "$KET_URL/api/v1/projects/prj_1/flags" \\\n  -H "authorization: Bearer $KET_TOKEN" \\\n  -H "content-type: application/json" \\\n  -d '{"key":"a'\\''b"}'`,
    );
    expect(
      curl(
        { ...entry, method: "GET", path: "/api/v1/envs/{env_id}/flags" },
        { env_id: "env_1", limit: 5, tags: ["x"] },
      ),
    ).toBe(
      `curl -X GET "$KET_URL/api/v1/envs/env_1/flags?limit=5" \\\n  -H "authorization: Bearer $KET_TOKEN"`,
    );
  });

  it("plan pointers are dropped from user text", () => {
    expect(
      stripPlanRefs("a (01 §13), b (plan 11 §12.4) c (OD-61, 04 §3.6) d (R-25) e (kept)"),
    ).toBe("a, b c d e (kept)");
  });

  it("field text is escaped; only code and bold become markup", () => {
    expect(inline("<b>x</b> `y` **z**")).toBe(
      "&lt;b&gt;x&lt;/b&gt; <code>y</code> <strong>z</strong>",
    );
    const html = fieldList({ a: { type: "string" }, b: { type: "integer" } }, ["b"], "q", {
      resolve: (s) => s,
      seen: new Set(),
      depth: 0,
    });
    expect(html.indexOf('id="q.b"')).toBeLessThan(html.indexOf('id="q.a"'));
  });
});

describe("check:coverage", () => {
  const root = mkdtempSync(join(tmpdir(), "ket-cov-"));
  const put = (rel: string, body: unknown) => {
    const p = join(root, rel);
    mkdirSync(dirname(p), { recursive: true });
    writeFileSync(p, typeof body === "string" ? body : JSON.stringify(body));
  };
  put("server/priv/openapi/ket.json", {
    paths: {
      "/a": { get: { ...op, operationId: "a.get", tags: ["a"], "x-ket-examples": [] } },
      "/i": { post: { operationId: "edge.i.post", tags: ["edge"] } },
    },
    components: { schemas },
  });
  put("docs/reference/api/a/a.get.md", "# a.get");
  put("docs/reference/api/edge/edge.i.post.md", "# edge");
  put("docs/reference/data/mcp.json", { tools: [tool] });
  put("docs/reference/mcp/flags.md", "### `flags_create`");
  put("docs/reference/data/config.json", { vars: [{ name: "KET_X", meaning: "" }] });
  put("docs/reference/env-vars.md", "`KET_X`");
  put("docs/reference/data/bill.json", { keys: [{ table: "ket", key: "port", text: "the port" }] });
  put("docs/reference/bill-toml.md", "`nope`");
  put("docs/reference/data/script-api.json", {
    globals: [
      {
        name: "utils",
        type: "Ket.Utils",
        doc: "Helpers.",
        examples: [{}],
        members: [{ name: "now", doc: "", examples: [] }],
      },
    ],
    interfaces: {},
  });

  it("names missing pages, rows, descriptions and examples; honours the allowlist and its ceiling", () => {
    const r = coverage(root, {
      routes: { match: ["edge.*"] },
      script: { ids: ["doc:utils.now", "example:utils.now", "doc:utils.gone"] },
      fields: { max_undocumented: 1 },
    });
    const text = r.problems.join("\n");
    expect(text).toContain("ops: example:a.get lacks a description or example");
    expect(text).not.toContain("edge.i.post: no page");
    expect(text).not.toContain("example:edge.i.post");
    expect(text).toContain("other: env:KET_X lacks");
    expect(text).toContain("bill [ket] port: no row in bill-toml.md");
    expect(text).toContain("script: doc:utils.gone is covered now");
    expect(text).not.toContain("doc:utils.now lacks");
    expect(text).toMatch(/\d+ schema fields lack a description, over the ceiling 1/);
    expect(r.stats.ops).toBe(1);
    rmSync(root, { recursive: true, force: true });
  });
});
