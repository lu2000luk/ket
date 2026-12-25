// The management API client (01 §9.4): each Op at its REST route, path params from the input, the rest as the JSON
// body (or the query string for GET/DELETE). Errors are problem+json `Ket.Error`s.
import { ApiError, CliError, type Fix, networkError } from "./errors.ts";
import routesJson from "./routes.json" with { type: "json" };

export { ApiError };

type Obj = Record<string, unknown>;
const routes = routesJson as unknown as Record<string, [string, string]>;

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
    if (!route)
      throw new CliError(
        `the CLI has no route for Op ${name}`,
        "update the CLI: npm i -g @ket/cli@latest",
      );
    const [method, template] = route;
    const rest: Obj = { ...input };
    const path = template.replace(/:([a-z_]+)/g, (_m, k: string) => {
      const v = rest[k];
      if (v === undefined || v === null || v === "")
        throw new CliError(`${name}: ${k} is required`, `pass ${k}; ket help lists the flags`);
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
    const res = await this.send(r.url, {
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
      const details = { ...(doc.details as Obj | undefined), request_id: doc.request_id };
      throw new ApiError(
        res.status,
        code,
        msg,
        details,
        typeof doc.cause === "string" ? doc.cause : undefined,
        doc.fix as Fix | undefined,
      );
    }
    return doc as T;
  }

  /** `fetch`, with an answerless request as a `network_error` that names the server. */
  private async send(url: string, init: RequestInit): Promise<Response> {
    try {
      return await (this.o.fetch ?? fetch)(url, init);
    } catch (e) {
      if (init.signal?.aborted) throw e;
      throw networkError(this.url, e);
    }
  }

  /** Server-sent events of `path` (the live tail, 02 §15): yields `{event, data}` until `signal` aborts. */
  async *sse(path: string, signal?: AbortSignal): AsyncGenerator<{ event: string; data: string }> {
    const res = await this.send(`${this.url}${path}`, {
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
