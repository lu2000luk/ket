import {
  getLlms,
  getOps,
  getPage,
  getScriptApi,
  getSearch,
  getVersionSite,
} from "../content/store.server.ts";
import { readFeatures } from "../features.ts";
import { clientKey, limiter } from "../mcp/rate.ts";
import { handleMcp, type McpSource } from "../mcp/server.ts";
import type { Route } from "./+types/mcp";

// `POST <base>/mcp` (30 §10.1): the site's docs MCP, stateless Streamable HTTP with JSON answers. Public docs, so no
// auth and CORS open to every origin; `GET` is 405 (no SSE stream).

const MAX_BODY = 65_536;
// `DOCS_MCP_RATE_LIMIT`: requests per second per client address, default 10, 0 = no limit
const RATE = Number(process.env.DOCS_MCP_RATE_LIMIT ?? 10);
const allow = Number.isFinite(RATE) && RATE > 0 ? limiter(RATE) : () => true;
// `DOCS_MCP_PROXY_HOPS`: trusted proxies in front of the server (default 1); the limit keys on the address the
// outermost trusted one saw, `0` ignores `X-Forwarded-For` (one shared bucket)
const HOPS = Number(process.env.DOCS_MCP_PROXY_HOPS ?? 1);

const CORS = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "POST, OPTIONS",
  "access-control-allow-headers":
    "content-type, accept, mcp-protocol-version, mcp-method, mcp-name, mcp-session-id, last-event-id",
  "access-control-max-age": "86400",
};

const source: McpSource = {
  site: getVersionSite,
  page: getPage,
  search: getSearch,
  llms: getLlms,
  ops: getOps,
  script: getScriptApi,
  origin: (process.env.DOCS_PUBLIC_URL ?? "").replace(/\/+$/, ""),
};

const rpcError = (
  status: number,
  code: number,
  message: string,
  headers: Record<string, string> = {},
) =>
  Response.json(
    { jsonrpc: "2.0", id: null, error: { code, message } },
    { status, headers: { ...CORS, "cache-control": "no-store", ...headers } },
  );

const off = () =>
  new Response("Not found\n", { status: 404, headers: { "content-type": "text/plain" } });

export function loader() {
  if (!readFeatures(process.env).mcp) return off();
  return new Response("Method not allowed: POST JSON-RPC messages here\n", {
    status: 405,
    headers: { ...CORS, allow: "POST, OPTIONS", "content-type": "text/plain; charset=utf-8" },
  });
}

export async function action({ request }: Route.ActionArgs) {
  if (!readFeatures(process.env).mcp) return off();
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  if (request.method !== "POST") return loader();
  if (!allow(clientKey(request.headers, Number.isInteger(HOPS) ? HOPS : 1)))
    return rpcError(429, -32000, `rate limited: at most ${RATE} requests per second`, {
      "retry-after": "1",
    });
  if (Number(request.headers.get("content-length") ?? 0) > MAX_BODY)
    return rpcError(413, -32600, "request too large");
  const text = await request.text();
  if (text.length > MAX_BODY) return rpcError(413, -32600, "request too large");
  let msg: unknown;
  try {
    msg = JSON.parse(text);
  } catch {
    return rpcError(400, -32700, "parse error: the body is not JSON");
  }
  if (Array.isArray(msg)) return rpcError(400, -32600, "batches are not supported");
  const reply = await handleMcp(msg, request.headers.get("mcp-protocol-version"), source);
  if (reply.status === 202) return new Response(null, { status: 202, headers: CORS });
  return Response.json(reply.body, { headers: { ...CORS, "cache-control": "no-store" } });
}
