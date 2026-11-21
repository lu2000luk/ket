// The client flag stream (05 §6.4): `POST /f/v1/stream` read through fetch's body reader, since
// EventSource cannot POST. A lazy chunk of the flags module, outside its 4 KB budget (05 F10).
import { tm } from "./util.ts";

export type StreamData = { version?: unknown; flags?: Record<string, Record<string, unknown>> };

export interface StreamDeps {
  open(signal: AbortSignal): Promise<Response>;
  /** A `values` (every flag) or `changed` (only these flags) event. */
  data(event: "values" | "changed", d: StreamData): void;
  /** A connection ended without `values`: `fails` in a row so far, Infinity when the server does not stream. */
  down(fails: number): void;
  log(...a: unknown[]): void;
}

const IDLE = 60_000;
const MIN = 500;
const MAX = 30_000;

/** Opens the stream and keeps it open; returns the function that closes it for good. */
export function openStream(d: StreamDeps): () => void {
  let closed = false;
  let fails = 0;
  let ac: AbortController | undefined;
  let t: ReturnType<typeof setTimeout> | undefined;

  const connect = async () => {
    const c = new AbortController();
    ac = c;
    let got = false;
    const idle = () => {
      clearTimeout(t);
      t = tm(() => c.abort(), IDLE);
    };
    try {
      const res = await d.open(c.signal);
      // Not an event stream (an old server, a 503 shedding load, a proxy): poll instead (§6.5 risks).
      if (
        !res.ok ||
        !res.body ||
        !res.headers.get("content-type")?.startsWith("text/event-stream")
      ) {
        await res.body?.cancel().catch(() => {});
        if (!closed) d.down(Infinity);
        closed = true;
        return;
      }
      const r = res.body.getReader();
      c.signal.addEventListener("abort", () => void r.cancel().catch(() => {}));
      const dec = new TextDecoder();
      let buf = "";
      idle();
      for (;;) {
        const { done, value } = await r.read();
        if (done || closed || c.signal.aborted) break;
        idle();
        buf += dec.decode(value, { stream: true });
        const parts = buf.split(/\r?\n\r?\n/);
        buf = parts.pop() as string;
        for (const p of parts) {
          let ev = "";
          const data: string[] = [];
          for (const l of p.split(/\r?\n/)) {
            const i = l.indexOf(":");
            const v = i < 0 ? "" : l.slice(i + 1).replace(/^ /, "");
            const f = i < 0 ? l : l.slice(0, i);
            if (f === "event") ev = v;
            else if (f === "data") data.push(v);
          }
          if ((ev === "values" || ev === "changed") && data.length) {
            d.data(ev, JSON.parse(data.join("\n")));
            if (ev === "values") got = true;
          }
        }
      }
    } catch (e) {
      d.log("flag stream failed", e);
    }
    clearTimeout(t);
    if (closed) return;
    fails = got ? 0 : fails + 1;
    if (fails) d.down(fails);
    // Jittered backoff: 0.5-1 s, doubling per failure in a row, at most 30 s.
    const ms = MIN * 2 ** Math.max(0, fails - 1);
    t = tm(() => void connect(), Math.min(MAX, ms * (1 + Math.random())));
  };

  void connect();
  return () => {
    closed = true;
    clearTimeout(t);
    ac?.abort();
  };
}
