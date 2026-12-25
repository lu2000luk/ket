// `ket mcp`: a stdio MCP server for stdio-only clients (07 §1), bridging newline-delimited JSON-RPC on stdin/stdout
// to the instance's Streamable HTTP endpoint `POST <url>/mcp`. Stateless like the server: each message is one POST.
// Headers are derived from the message as an HTTP client would send them: `MCP-Protocol-Version` (the `_meta` version,
// or the version `initialize` negotiated), and on 2026-07-28 messages `Mcp-Method` / `Mcp-Name`; a compat
// `Mcp-Session-Id` from `initialize` is echoed. Only node builtins: it must start fast inside an MCP client.
import { createInterface } from "node:readline";
import { ApiError, errorText, networkError } from "./errors.ts";

type Obj = Record<string, unknown>;

export interface BridgeOptions {
  /** the instance, e.g. https://ket.example.com */
  url: string;
  token?: string;
  /** `toolsets`, `read_only`, `profile` query parameters of /mcp */
  query?: Record<string, string>;
  input?: NodeJS.ReadableStream;
  write?: (line: string) => void;
  err?: (s: string) => void;
  fetch?: typeof fetch;
  userAgent?: string;
}

const PV = "io.modelcontextprotocol/protocolVersion";
const NAME_SOURCE: Record<string, string> = {
  "tools/call": "name",
  "prompts/get": "name",
  "resources/read": "uri",
};

/** Header-safe value: printable ASCII as is, anything else as `=?base64?…?=` (2026-07-28). */
export function headerValue(v: string): string {
  return /^[\x20-\x7e]+$/.test(v) && v === v.trim() && !v.startsWith("=?base64?")
    ? v
    : `=?base64?${Buffer.from(v, "utf8").toString("base64")}?=`;
}

/** Runs the bridge until stdin closes; resolves when every pending reply is written. */
export async function runMcpBridge(o: BridgeOptions): Promise<void> {
  const endpoint = new URL(`${o.url.replace(/\/+$/, "")}/mcp`);
  for (const [k, v] of Object.entries(o.query ?? {})) endpoint.searchParams.set(k, v);
  const doFetch = o.fetch ?? fetch;
  const write = o.write ?? ((l: string) => process.stdout.write(`${l}\n`));
  const err = o.err ?? ((s: string) => process.stderr.write(s));
  let legacyVersion: string | undefined;
  let session: string | undefined;
  const pending = new Set<Promise<void>>();

  const send = async (msg: Obj) => {
    const params = (msg.params ?? {}) as Obj;
    const meta = (params._meta ?? {}) as Obj;
    const headers: Record<string, string> = {
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      "user-agent": o.userAgent ?? "ket-cli-mcp",
    };
    if (o.token) headers.authorization = `Bearer ${o.token}`;
    const modern = typeof meta[PV] === "string" ? (meta[PV] as string) : undefined;
    const version = modern ?? (msg.method === "initialize" ? undefined : legacyVersion);
    if (version) headers["mcp-protocol-version"] = version;
    if (modern && typeof msg.method === "string") {
      headers["mcp-method"] = msg.method;
      const field = NAME_SOURCE[msg.method];
      if (field && typeof params[field] === "string")
        headers["mcp-name"] = headerValue(params[field] as string);
    }
    if (session && !modern && msg.method !== "initialize") headers["mcp-session-id"] = session;

    const isRequest = "id" in msg && typeof msg.method === "string";
    let res: Response;
    try {
      res = await doFetch(endpoint, { method: "POST", headers, body: JSON.stringify(msg) });
    } catch (e) {
      if (isRequest)
        write(JSON.stringify(rpcError(msg.id, -32603, oneLine(networkError(o.url, e)))));
      return;
    }
    const sid = res.headers.get("mcp-session-id");
    if (msg.method === "initialize" && sid) session = sid;
    if (res.status === 202) return;
    const text = await res.text();
    const type = res.headers.get("content-type") ?? "";
    const replies = type.includes("text/event-stream") ? sseData(text) : [text];
    let answered = false;
    for (const r of replies) {
      try {
        const body = JSON.parse(r) as Obj;
        if (body.jsonrpc !== "2.0") continue;
        if (msg.method === "initialize" && body.result)
          legacyVersion = (body.result as Obj).protocolVersion as string;
        write(JSON.stringify(body.id === null && isRequest ? { ...body, id: msg.id } : body));
        answered = true;
      } catch {}
    }
    if (!answered && isRequest)
      write(
        JSON.stringify(
          rpcError(
            msg.id,
            -32603,
            oneLine(
              new ApiError(
                res.status,
                `http_${res.status}`,
                `HTTP ${res.status} from ${o.url}/mcp`,
              ),
            ),
          ),
        ),
      );
    if (res.status === 401)
      err(
        "ket mcp: the server refused the token: it was revoked or has expired\n  Fix: ket login, or set KET_TOKEN\n",
      );
  };

  const rl = createInterface({
    input: o.input ?? process.stdin,
    crlfDelay: Number.POSITIVE_INFINITY,
  });
  for await (const line of rl) {
    if (!line.trim()) continue;
    let msg: Obj;
    try {
      msg = JSON.parse(line) as Obj;
    } catch {
      write(JSON.stringify(rpcError(null, -32700, "parse error")));
      continue;
    }
    if (typeof msg !== "object" || msg === null || Array.isArray(msg)) {
      write(JSON.stringify(rpcError(null, -32600, "invalid request")));
      continue;
    }
    // requests may be answered out of order (JSON-RPC ids pair them); initialize goes first
    const p: Promise<void> = send(msg).finally(() => pending.delete(p));
    pending.add(p);
    if (msg.method === "initialize") await p;
  }
  await Promise.all(pending);
}

const oneLine = (e: ApiError) =>
  errorText(e)
    .trim()
    .replace(/\s*\n\s*/g, ". ");

function rpcError(id: unknown, code: number, message: string) {
  return { jsonrpc: "2.0", id: id ?? null, error: { code, message } };
}

function sseData(text: string): string[] {
  const out: string[] = [];
  for (const ev of text.split(/\r?\n\r?\n/)) {
    const data = ev
      .split(/\r?\n/)
      .filter((l) => l.startsWith("data:"))
      .map((l) => l.slice(5).trimStart())
      .join("\n");
    if (data) out.push(data);
  }
  return out;
}
