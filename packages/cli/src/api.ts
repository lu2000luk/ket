// The management API client (01 §9.4): each Op at its REST route, path params from the input, the rest as the JSON
// body (or the query string for GET/DELETE). Errors are problem+json `Ket.Error`s.
import routesJson from "./routes.json" with { type: "json" };

type Obj = Record<string, unknown>;
const routes = routesJson as unknown as Record<string, [string, string]>;

export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  readonly details?: unknown;
  constructor(status: number, code: string, message: string, details?: unknown) {
    super(message);
    this.status = status;
    this.code = code;
    this.details = details;
  }
}

export interface ApiOptions {
  url: string;
  token?: string;
  fetch?: typeof fetch;
  userAgent?: string;
}

export class Api {
  readonly url: string;
  private o: ApiOptions;
  constructor(o: ApiOptions) {
    this.o = o;
    this.url = o.url.replace(/\/+$/, "");
  }

  /** The request of Op `name` with `input`: method, URL and body. */
  request(name: string, input: Obj): { method: string; url: string; body?: string } {
    const route = routes[name];
    if (!route) throw new Error(`the CLI has no route for Op ${name}`);
    const [method, template] = route;
    const rest: Obj = { ...input };
    const path = template.replace(/:([a-z_]+)/g, (_m, k: string) => {
      const v = rest[k];
      if (v === undefined || v === null || v === "") throw new Error(`${name}: ${k} is required`);
      delete rest[k];
      return encodeURIComponent(String(v));
    });
    const entries = Object.entries(rest).filter(([, v]) => v !== undefined);
    if (method === "GET" || method === "DELETE") {
      const q = new URLSearchParams();
      for (const [k, v] of entries)
        for (const x of Array.isArray(v) ? v : [v])
          q.append(k, typeof x === "object" ? JSON.stringify(x) : String(x));
      const qs = q.toString();
      return { method, url: `${this.url}${path}${qs ? `?${qs}` : ""}` };
    }
    return { method, url: `${this.url}${path}`, body: JSON.stringify(Object.fromEntries(entries)) };
  }

  headers(extra: Record<string, string> = {}): Record<string, string> {
    return {
      accept: "application/json",
      "user-agent": this.o.userAgent ?? "ket-cli",
      ...(this.o.token ? { authorization: `Bearer ${this.o.token}` } : {}),
      ...extra,
    };
  }

  async call<T = Obj>(name: string, input: Obj = {}): Promise<T> {
    const r = this.request(name, input);
    const res = await (this.o.fetch ?? fetch)(r.url, {
      method: r.method,
      headers: this.headers(r.body ? { "content-type": "application/json" } : {}),
      body: r.body,
    });
    const text = await res.text();
    let doc: Obj = {};
    try {
      doc = text ? (JSON.parse(text) as Obj) : {};
    } catch {
      doc = { detail: text.slice(0, 200) };
    }
    if (!res.ok) {
      const code = typeof doc.code === "string" ? doc.code : `http_${res.status}`;
      const msg = String(
        doc.detail ?? doc.title ?? doc.message ?? `${name} answered ${res.status}`,
      );
      throw new ApiError(res.status, code, msg, doc.details);
    }
    return doc as T;
  }

  /** Server-sent events of `path` (the live tail, 02 §15): yields `{event, data}` until `signal` aborts. */
  async *sse(path: string, signal?: AbortSignal): AsyncGenerator<{ event: string; data: string }> {
    const res = await (this.o.fetch ?? fetch)(`${this.url}${path}`, {
      headers: this.headers({ accept: "text/event-stream" }),
      signal,
    });
    if (!res.ok || !res.body)
      throw new ApiError(res.status, `http_${res.status}`, `tail answered ${res.status}`);
    const dec = new TextDecoder();
    let buf = "";
    for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
      buf += dec.decode(chunk, { stream: true }).replace(/\r\n/g, "\n");
      let i = buf.indexOf("\n\n");
      while (i >= 0) {
        const frame = buf.slice(0, i);
        buf = buf.slice(i + 2);
        let event = "message";
        const data: string[] = [];
        for (const line of frame.split("\n")) {
          if (line.startsWith("event:")) event = line.slice(6).trim();
          else if (line.startsWith("data:")) data.push(line.slice(5).trimStart());
        }
        if (data.length) yield { event, data: data.join("\n") };
        i = buf.indexOf("\n\n");
      }
    }
  }
}

export const opRoutes = routes;
