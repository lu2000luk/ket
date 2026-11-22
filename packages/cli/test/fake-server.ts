// A stand-in Ket server for CLI tests: the Op REST routes the CLI calls (routes.json), answered from handlers, with
// every request recorded. Problem+json errors like the real API.
import { createServer, type Server } from "node:http";

type Obj = Record<string, unknown>;
export interface Req {
  method: string;
  path: string;
  query: Record<string, string>;
  headers: Record<string, string | string[] | undefined>;
  body: Obj;
}
export type Handler = (
  r: Req,
  params: Record<string, string>,
) => { status?: number; body?: unknown; sse?: string[] } | undefined;

export async function fakeKet(routes: Record<string, Handler>) {
  const reqs: Req[] = [];
  const compiled = Object.entries(routes).map(([k, h]) => {
    const [method, tpl] = k.split(" ");
    const names: string[] = [];
    const re = new RegExp(
      `^${tpl.replace(/:([a-z_]+)/g, (_m, n: string) => {
        names.push(n);
        return "([^/]+)";
      })}$`,
    );
    return { method, re, names, h };
  });
  const server: Server = createServer((req, res) => {
    let raw = "";
    req.on("data", (c: Buffer) => (raw += c.toString()));
    req.on("end", () => {
      const u = new URL(req.url ?? "/", "http://x");
      const r: Req = {
        method: req.method ?? "",
        path: u.pathname,
        query: Object.fromEntries(u.searchParams),
        headers: req.headers,
        body: parse(raw),
      };
      reqs.push(r);
      for (const c of compiled) {
        const m = c.method === r.method ? c.re.exec(r.path) : null;
        if (!m) continue;
        const params = Object.fromEntries(c.names.map((n, i) => [n, decodeURIComponent(m[i + 1])]));
        const a = c.h(r, params) ?? {};
        if (a.sse) {
          res.writeHead(200, { "content-type": "text/event-stream" });
          for (const f of a.sse) res.write(f);
          res.end();
          return;
        }
        const status = a.status ?? 200;
        res.writeHead(status, {
          "content-type": status >= 400 ? "application/problem+json" : "application/json",
        });
        res.end(JSON.stringify(a.body ?? {}));
        return;
      }
      res.writeHead(404, { "content-type": "application/problem+json" });
      res.end(JSON.stringify({ code: "not_found", detail: `no route ${r.method} ${r.path}` }));
    });
  });
  await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
  const url = `http://127.0.0.1:${(server.address() as { port: number }).port}`;
  return {
    url,
    reqs,
    close: () => {
      server.closeAllConnections();
      return new Promise((ok) => server.close(ok));
    },
  };
}

export const problem = (status: number, code: string, detail: string) => ({
  status,
  body: { type: "about:blank", title: code, status, code, detail },
});

function parse(raw: string): Obj {
  if (!raw) return {};
  try {
    return JSON.parse(raw) as Obj;
  } catch {
    return Object.fromEntries(new URLSearchParams(raw));
  }
}
