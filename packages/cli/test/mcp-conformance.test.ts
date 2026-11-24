// MCP conformance harness (07 §4.14, roadmap #108): the official MCP TypeScript SDK client against a running Ket
// node, over Streamable HTTP in both protocol eras (2026-07-28 pinned, 2025-11-25 compat) and over stdio through
// `ket mcp`. Started by server/test/ket_web/mcp_conformance_test.exs, which boots the node, seeds an org and passes:
//   KET_MCP_URL (base URL), KET_MCP_TOKEN (a ket_pat_ with mcp:connect), KET_MCP_PROJECT_ID, KET_MCP_ENV_ID,
//   KET_MCP_BRIDGE (optional: the `ket` entry to spawn, default src/bin.ts).
// Without KET_MCP_URL every case is skipped, so `pnpm --filter @ket/cli test` stays offline.
import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { Client, ProtocolError, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const URL_BASE = process.env.KET_MCP_URL;
const TOKEN = process.env.KET_MCP_TOKEN ?? "";
const PROJECT = process.env.KET_MCP_PROJECT_ID ?? "";
const ENV = process.env.KET_MCP_ENV_ID ?? "";
const BRIDGE =
  process.env.KET_MCP_BRIDGE ?? fileURLToPath(new URL("../src/bin.ts", import.meta.url));
const skip = URL_BASE
  ? false
  : "KET_MCP_URL not set (run by server/test/ket_web/mcp_conformance_test.exs)";
const MODERN = "2026-07-28";

type Obj = Record<string, unknown>;

function http(query = ""): StreamableHTTPClientTransport {
  return new StreamableHTTPClientTransport(new URL(`${URL_BASE}/mcp${query}`), {
    requestInit: { headers: { authorization: `Bearer ${TOKEN}` } },
  });
}

function client(modern: boolean): Client {
  return new Client(
    { name: "ket-conformance", version: "1.0.0" },
    modern ? { versionNegotiation: { mode: { pin: MODERN } } } : {},
  );
}

async function connected(modern: boolean, query = ""): Promise<Client> {
  const c = client(modern);
  await c.connect(http(query));
  return c;
}

const structured = (r: Obj) => r.structuredContent as Obj;

for (const era of ["modern", "legacy"] as const) {
  const modern = era === "modern";

  describe(`Streamable HTTP, ${modern ? MODERN : "2025-11-25 compat"}`, { skip }, () => {
    let c: Client;
    before(async () => {
      c = await connected(modern);
    });
    after(async () => {
      await c?.close();
    });

    it("negotiates the era and names the server", () => {
      assert.equal(c.getServerVersion()?.name, "ket");
      assert.equal(c.getProtocolEra(), era);
      if (modern) assert.equal(c.getNegotiatedProtocolVersion(), MODERN);
      else assert.equal(c.getNegotiatedProtocolVersion(), "2025-11-25");
      const caps = c.getServerCapabilities();
      assert.ok(caps?.tools && caps.resources && caps.prompts && caps.completions);
    });

    it("lists the core tools from the Op registry, deterministically", async () => {
      const { tools } = await c.listTools();
      const names = tools.map((t) => t.name);
      for (const n of [
        "projects_list",
        "environments_list",
        "docs_search",
        "ops_search",
        "ops_call",
      ])
        assert.ok(names.includes(n), `missing ${n}`);
      assert.equal(new Set(names).size, names.length);
      for (const t of tools) {
        assert.equal(t.inputSchema.type, "object", t.name);
        assert.ok(t.description && t.description.length > 0, t.name);
      }
      const again = await (modern ? connected(true) : Promise.resolve(c));
      assert.deepEqual(
        (await again.listTools()).tools.map((t) => t.name),
        names,
      );
      if (again !== c) await again.close();
    });

    it("calls tools; structured output validates against the outputSchema", async () => {
      const projects = await c.callTool({ name: "projects_list", arguments: {} });
      assert.equal(projects.isError, false);
      const ps = structured(projects).projects as Obj[];
      assert.ok(ps.some((p) => p.id === PROJECT));

      const envs = await c.callTool({
        name: "environments_list",
        arguments: { project_id: PROJECT },
      });
      assert.ok((structured(envs).environments as Obj[]).some((e) => e.id === ENV));

      const docs = await c.callTool({
        name: "docs_search",
        arguments: { query: "connectors database" },
      });
      assert.ok((structured(docs).results as Obj[]).length > 0);
    });

    it("meta-tools: ops_search, ops_describe, ops_call", async () => {
      const found = await c.callTool({ name: "ops_search", arguments: { query: "list projects" } });
      const hits = structured(found).results as Obj[];
      assert.ok(hits.some((h) => h.name === "projects_list"));

      const d = await c.callTool({ name: "ops_describe", arguments: { name: "flags_list" } });
      assert.equal(structured(d).op, "flags.list");
      assert.equal((structured(d).input_schema as Obj).type, "object");

      const called = await c.callTool({
        name: "ops_call",
        arguments: { name: "environments_list", input: { project_id: PROJECT } },
      });
      assert.equal(called.isError, false);
      assert.equal(structured(called).op, "environments.list");
    });

    it("tool errors: bad input is a tool result, an unknown tool a protocol error", async () => {
      const bad = await c.callTool({
        name: "environments_list",
        arguments: { project_id: PROJECT, nope: 1 },
      });
      assert.equal(bad.isError, true);
      assert.equal(structured(bad).code, "invalid_input");
      assert.ok(Array.isArray(structured(bad).errors));

      await assert.rejects(
        c.callTool({ name: "no_such_tool", arguments: {} }),
        (e: unknown) => e instanceof ProtocolError && (e as ProtocolError).code === -32602,
      );
    });

    it("resources: concrete, templates, read, completion", async () => {
      const { resources } = await c.listResources();
      const uris = resources.map((r) => r.uri);
      for (const u of ["ket://projects", "ket://script-types/index.d.ts", "ket://docs/llms.txt"])
        assert.ok(uris.includes(u), u);

      const { resourceTemplates } = await c.listResourceTemplates();
      assert.ok(resourceTemplates.some((t) => t.uriTemplate === "ket://env/{env_id}/flags"));

      const p = await c.readResource({ uri: "ket://projects" });
      const body = JSON.parse((p.contents[0] as { text: string }).text) as { projects: Obj[] };
      assert.ok(body.projects.some((x) => x.id === PROJECT));

      const flags = await c.readResource({ uri: `ket://env/${ENV}/flags` });
      assert.equal(flags.contents[0].mimeType, "application/json");

      const llms = await c.readResource({ uri: "ket://docs/llms.txt" });
      assert.match((llms.contents[0] as { text: string }).text, /^# Ket/);

      const types = await c.readResource({ uri: "ket://script-types/index.d.ts" });
      assert.ok((types.contents[0] as { text: string }).text.length > 1000);

      await assert.rejects(c.readResource({ uri: "ket://nope" }), ProtocolError);

      const done = await c.complete({
        ref: { type: "ref/resource", uri: "ket://env/{env_id}/flags" },
        argument: { name: "env_id", value: "" },
      });
      assert.ok(done.completion.values.includes(ENV));
    });

    it("prompts: list and render", async () => {
      const { prompts } = await c.listPrompts();
      assert.ok(prompts.length >= 9);
      const p = await c.getPrompt({
        name: "investigate_issue",
        arguments: { env_id: ENV, issue_id: "iss_x" },
      });
      const text = (p.messages[0].content as { text: string }).text;
      assert.match(text, /iss_x/);
      await assert.rejects(
        c.getPrompt({ name: "investigate_issue", arguments: {} }),
        ProtocolError,
      );
    });

    // 2026-07-28 removed ping (the SDK refuses to send it); compat clients still ping
    it("ping (compat)", { skip: modern }, async () => {
      await c.ping();
    });
  });
}

describe("toolsets, read-only and the docs profile", { skip }, () => {
  it("?toolsets=all lists more than core; ?read_only=1 only read tools", async () => {
    const core = await connected(true);
    const all = await connected(true, "?toolsets=all");
    const ro = await connected(true, "?toolsets=all&read_only=1");
    try {
      const n = (await core.listTools()).tools.length;
      const allTools = (await all.listTools()).tools;
      assert.ok(allTools.length > n);
      const roTools = (await ro.listTools()).tools;
      assert.ok(roTools.length > 0 && roTools.every((t) => t.annotations?.readOnlyHint === true));
    } finally {
      await Promise.all([core.close(), all.close(), ro.close()]);
    }
  });

  it("?profile=docs serves only the docs tools and resources", async () => {
    const c = await connected(true, "?profile=docs");
    try {
      const names = (await c.listTools()).tools.map((t) => t.name).sort();
      assert.deepEqual(names, ["docs_read", "docs_script_api", "docs_search", "ops_describe"]);
      const page = await c.callTool({
        name: "docs_read",
        arguments: { path: "guides/connectors.md" },
      });
      assert.match(structured(page).markdown as string, /Connect/);
    } finally {
      await c.close();
    }
  });
});

describe("stdio through ket mcp", { skip }, () => {
  for (const modern of [true, false]) {
    it(`${modern ? MODERN : "2025-11-25"} over stdio`, async () => {
      const c = client(modern);
      await c.connect(
        new StdioClientTransport({
          command: process.execPath,
          args: [BRIDGE, "mcp", "--url", URL_BASE as string],
          env: { ...(process.env as Record<string, string>), KET_TOKEN: TOKEN },
          stderr: "pipe",
        }),
      );
      try {
        assert.equal(c.getServerVersion()?.name, "ket");
        const names = (await c.listTools()).tools.map((t) => t.name);
        assert.ok(names.includes("projects_list"));
        const r = await c.callTool({ name: "docs_search", arguments: { query: "consent" } });
        assert.equal(r.isError, false);
        const res = await c.readResource({ uri: "ket://projects" });
        assert.ok(res.contents.length === 1);
      } finally {
        await c.close();
      }
    });
  }
});

describe("HTTP edges", { skip }, () => {
  const post = (body: unknown, headers: Record<string, string> = {}, token = TOKEN) =>
    fetch(`${URL_BASE}/mcp`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${token}`, ...headers },
      body: JSON.stringify(body),
    });
  const meta = (v: string) => ({
    "io.modelcontextprotocol/protocolVersion": v,
    "io.modelcontextprotocol/clientCapabilities": {},
  });

  it("GET is 405 Allow: POST", async () => {
    const r = await fetch(`${URL_BASE}/mcp`, { headers: { authorization: `Bearer ${TOKEN}` } });
    assert.equal(r.status, 405);
    assert.equal(r.headers.get("allow"), "POST");
  });

  it("no or a bad token is 401 with the resource metadata challenge", async () => {
    const r = await post({ jsonrpc: "2.0", id: 1, method: "ping" }, {}, "ket_pat_nope");
    assert.equal(r.status, 401);
    assert.match(
      r.headers.get("www-authenticate") ?? "",
      /resource_metadata="[^"]+\/\.well-known\/oauth-protected-resource\/mcp"/,
    );
  });

  it("an unknown protocol version is -32022 with the supported list", async () => {
    const r = await post({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/list",
      params: { _meta: meta("2099-01-01") },
    });
    assert.equal(r.status, 400);
    const body = (await r.json()) as { error: { code: number; data: { supported: string[] } } };
    assert.equal(body.error.code, -32022);
    assert.ok(body.error.data.supported.includes(MODERN));
  });

  it("a 2026-07-28 request whose Mcp-Method header lies is -32020", async () => {
    const r = await post(
      { jsonrpc: "2.0", id: 1, method: "tools/list", params: { _meta: meta(MODERN) } },
      { "mcp-method": "prompts/list", "mcp-protocol-version": MODERN },
    );
    assert.equal(r.status, 400);
    assert.equal(((await r.json()) as { error: { code: number } }).error.code, -32020);
  });

  it("a notification is 202", async () => {
    const r = await post({ jsonrpc: "2.0", method: "notifications/initialized" });
    assert.equal(r.status, 202);
  });
});
