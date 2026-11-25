// `ket mcp` stdio bridge (src/mcp.ts) against a fake fetch: header derivation, the compat session, 202s and errors.
import assert from "node:assert/strict";
import { Readable } from "node:stream";
import { test } from "node:test";
import { headerValue, runMcpBridge } from "../src/mcp.ts";

type Call = { url: string; headers: Record<string, string>; body: Record<string, unknown> };

async function bridge(lines: unknown[], answer: (c: Call) => Response) {
  const calls: Call[] = [];
  const out: string[] = [];
  await runMcpBridge({
    url: "https://ket.test/",
    token: "ket_pat_x",
    query: { toolsets: "all" },
    input: Readable.from(lines.map((l) => `${typeof l === "string" ? l : JSON.stringify(l)}\n`)),
    write: (l) => out.push(l),
    err: () => {},
    fetch: (async (url: URL, init: RequestInit) => {
      const c = {
        url: String(url),
        headers: init.headers as Record<string, string>,
        body: JSON.parse(init.body as string),
      };
      calls.push(c);
      return answer(c);
    }) as typeof fetch,
  });
  return { calls, out: out.map((l) => JSON.parse(l)) };
}

const json = (body: unknown, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), {
    headers: { "content-type": "application/json", ...headers },
  });

test("2026-07-28 messages carry Mcp-Method, Mcp-Name and the version header", async () => {
  const meta = { "io.modelcontextprotocol/protocolVersion": "2026-07-28" };
  const { calls, out } = await bridge(
    [{ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "docs_search", _meta: meta } }],
    (c) => json({ jsonrpc: "2.0", id: c.body.id, result: { content: [] } }),
  );
  assert.equal(calls[0].url, "https://ket.test/mcp?toolsets=all");
  assert.equal(calls[0].headers.authorization, "Bearer ket_pat_x");
  assert.equal(calls[0].headers["mcp-method"], "tools/call");
  assert.equal(calls[0].headers["mcp-name"], "docs_search");
  assert.equal(calls[0].headers["mcp-protocol-version"], "2026-07-28");
  assert.deepEqual(out, [{ jsonrpc: "2.0", id: 1, result: { content: [] } }]);
});

test("compat: initialize's version and session id ride on later messages; notifications answer nothing", async () => {
  const { calls, out } = await bridge(
    [
      { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25" } },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: 2, method: "tools/list" },
    ],
    (c) =>
      c.body.method === "initialize"
        ? json(
            { jsonrpc: "2.0", id: 1, result: { protocolVersion: "2025-11-25" } },
            { "mcp-session-id": "v1.s" },
          )
        : c.body.id === undefined
          ? new Response(null, { status: 202 })
          : json({ jsonrpc: "2.0", id: c.body.id, result: { tools: [] } }),
  );
  assert.equal(calls[0].headers["mcp-session-id"], undefined);
  assert.equal(calls[2].headers["mcp-session-id"], "v1.s");
  assert.equal(calls[2].headers["mcp-protocol-version"], "2025-11-25");
  assert.equal(calls[2].headers["mcp-method"], undefined);
  assert.deepEqual(
    out.map((o) => o.id),
    [1, 2],
  );
});

test("HTTP errors without a JSON-RPC body and bad lines still answer the request", async () => {
  const { out } = await bridge(
    ["{nope", "null", "[1]", { jsonrpc: "2.0", id: 7, method: "ping" }],
    () => new Response("", { status: 429 }),
  );
  assert.equal(out[0].error.code, -32700);
  assert.equal(out[1].error.code, -32600);
  assert.equal(out[2].error.code, -32600);
  assert.equal(out[3].id, 7);
  assert.equal(out[3].error.code, -32603);
});

test("headerValue base64-encodes non-ASCII", () => {
  assert.equal(headerValue("ket://projects"), "ket://projects");
  assert.equal(headerValue("ü"), `=?base64?${Buffer.from("ü").toString("base64")}?=`);
});
