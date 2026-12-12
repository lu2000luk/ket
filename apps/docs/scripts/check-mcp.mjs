// check:mcp (30 §16): MCP conformance of the built site server. The official MCP TypeScript SDK client
// (`@modelcontextprotocol/client` 2.4.0) talks to `build/server` on port 0 in both protocol eras (2026-07-28 pinned,
// 2025-11-25 compat): the five tools, their structured output against their output schemas, errors as tool
// results, resources and templates, and the HTTP edges (GET 405, bad JSON 400, notifications 202).
//   pnpm --filter @ket/docs build && pnpm --filter @ket/docs check:mcp
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { createRequestListener } from "@react-router/node";

const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
process.chdir(app); // the server reads .data/latest from its working directory
process.env.DOCS_MCP_RATE_LIMIT = "0";
const build = await import(pathToFileURL(join(app, "build", "server", "index.js")).href);
const server = createServer(createRequestListener({ build, mode: "production" }));
await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
const { port } = server.address();
const base = `http://127.0.0.1:${port}${build.basename ?? "/"}`;
const endpoint = new URL("mcp", base.endsWith("/") ? base : `${base}/`);
const MODERN = "2026-07-28";
const TOOLS = ["docs_read", "docs_script_api", "docs_search", "docs_sections", "ops_describe"];
let checks = 0;
const check = async (name, fn) => {
  try {
    await fn();
    checks++;
  } catch (e) {
    console.error(`check:mcp: ${name}: ${e.message}`);
    process.exitCode = 1;
  }
};

try {
  for (const modern of [true, false]) {
    const era = modern ? "modern" : "legacy";
    const c = new Client(
      { name: "ket-docs-check", version: "1.0.0" },
      modern ? { versionNegotiation: { mode: { pin: MODERN } } } : {},
    );
    await c.connect(new StreamableHTTPClientTransport(endpoint));
    const call = async (name, args) => {
      const r = await c.callTool({ name, arguments: args });
      assert.equal(r.isError, false, `${name}: ${JSON.stringify(r.structuredContent)}`);
      return r.structuredContent;
    };
    await check(`${era}: negotiation`, () => {
      assert.equal(c.getServerVersion()?.name, "ket-docs");
      assert.equal(c.getProtocolEra(), era);
      assert.equal(c.getNegotiatedProtocolVersion(), modern ? MODERN : "2025-11-25");
      const caps = c.getServerCapabilities();
      assert.ok(caps?.tools && caps.resources);
    });
    await check(`${era}: tools/list`, async () => {
      const { tools } = await c.listTools();
      assert.deepEqual(tools.map((t) => t.name).sort(), TOOLS);
      for (const t of tools) assert.equal(t.inputSchema.type, "object", t.name);
    });
    await check(`${era}: docs_search and docs_read`, async () => {
      const { results } = await call("docs_search", { query: "backup restore", limit: 3 });
      assert.ok(results.length > 0 && results.length <= 3);
      const hit = results.find((r) => r.section) ?? results[0];
      const page = await call("docs_read", { path: hit.path });
      assert.match(page.markdown, /^# /);
      if (hit.section) {
        const part = await call("docs_read", { path: `${hit.path}.md`, section: hit.section });
        assert.ok(part.markdown.length < page.markdown.length);
      }
      const ops = await call("docs_search", { query: "flags.list", kind: "op" });
      assert.equal(ops.results[0].title, "flags.list");
    });
    await check(`${era}: docs_sections`, async () => {
      const root = await call("docs_sections", {});
      assert.ok(root.sections.length >= 1);
      const first = root.sections[0];
      const sub = await call("docs_sections", { path: first.path });
      assert.ok(Array.isArray(sub.sections));
    });
    await check(`${era}: docs_script_api and ops_describe`, async () => {
      const s = await call("docs_script_api", { symbol: "utils" });
      assert.match(s.declaration, /utils/);
      const d = await call("ops_describe", { name: "flags.list" });
      assert.equal(d.name, "flags_list");
      assert.equal(d.input_schema.type, "object");
    });
    await check(`${era}: tool errors`, async () => {
      const bad = await c.callTool({ name: "docs_read", arguments: { path: "no/such/page" } });
      assert.equal(bad.isError, true);
      assert.equal(bad.structuredContent.code, "not_found");
      const invalid = await c.callTool({ name: "docs_search", arguments: { query: "" } });
      assert.equal(invalid.structuredContent.code, "invalid_input");
    });
    await check(`${era}: resources`, async () => {
      const { resources } = await c.listResources();
      assert.ok(resources.some((r) => r.uri === "ket://docs/llms.txt"));
      const { resourceTemplates } = await c.listResourceTemplates();
      assert.equal(resourceTemplates[0].uriTemplate, "ket://docs/{+path}");
      const llms = await c.readResource({ uri: "ket://docs/llms.txt" });
      assert.match(llms.contents[0].text, /^# /);
    });
    await c.close();
  }

  await check("http: GET 405, bad JSON 400, notification 202, unsupported version", async () => {
    assert.equal((await fetch(endpoint)).status, 405);
    const post = (body, headers = {}) =>
      fetch(endpoint, {
        method: "POST",
        headers: { "content-type": "application/json", accept: "application/json", ...headers },
        body,
      });
    assert.equal((await post("{")).status, 400);
    assert.equal(
      (await post(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }))).status,
      202,
    );
    const r = await post(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }), {
      "mcp-protocol-version": "1999-01-01",
    });
    assert.equal((await r.json()).error.code, -32022);
  });
} finally {
  server.close();
}
console.log(`check:mcp: ${checks} checks${process.exitCode ? ", failures above" : " passed"}`);
