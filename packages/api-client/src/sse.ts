/** One server-sent event as the WHATWG parser dispatches it. */
export interface SseMessage {
  /** `message` when the server named none */
  event: string;
  data: string;
  /** the last `id:` seen on the stream so far (what `Last-Event-ID` resends) */
  id: string | null;
  /** the last `retry:` (ms) seen so far */
  retry: number | null;
}

/**
 * Parses a `text/event-stream` body (HTML Living Standard §9.2.6): `event`, `data` (joined with newlines), `id`,
 * `retry`; `:` comment lines (heartbeats) and unknown fields are skipped, an event with no data is not dispatched.
 */
export async function* parseSse(body: ReadableStream<Uint8Array>): AsyncGenerator<SseMessage> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let buf = "";
  let event = "";
  let data: string[] = [];
  let id: string | null = null;
  let retry: number | null = null;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return;
      buf += decoder.decode(value, { stream: true });
      let nl = buf.search(/\r\n|\r|\n/);
      while (nl >= 0) {
        // a lone \r at the end may be the first half of \r\n: wait for more
        if (buf[nl] === "\r" && nl === buf.length - 1) break;
        const line = buf.slice(0, nl);
        buf = buf.slice(buf[nl] === "\r" && buf[nl + 1] === "\n" ? nl + 2 : nl + 1);
        if (line === "") {
          if (data.length > 0)
            yield { event: event || "message", data: data.join("\n"), id, retry };
          event = "";
          data = [];
        } else if (!line.startsWith(":")) {
          const colon = line.indexOf(":");
          const field = colon < 0 ? line : line.slice(0, colon);
          let v = colon < 0 ? "" : line.slice(colon + 1);
          if (v.startsWith(" ")) v = v.slice(1);
          if (field === "event") event = v;
          else if (field === "data") data.push(v);
          else if (field === "id" && !v.includes("\0")) id = v;
          else if (field === "retry" && /^\d+$/.test(v)) retry = Number(v);
        }
        nl = buf.search(/\r\n|\r|\n/);
      }
    }
  } finally {
    // also when the consumer stops early: closes the connection
    await reader.cancel().catch(() => {});
  }
}

/** Writes one event in `text/event-stream` form (used by the mock server and tests). */
export function formatSse(event: string, data: unknown, id?: string): string {
  const text = typeof data === "string" ? data : JSON.stringify(data);
  const lines = text.split(/\r\n|\r|\n/).map((l) => `data: ${l}\n`);
  return `${id === undefined ? "" : `id: ${id}\n`}event: ${event}\n${lines.join("")}\n`;
}
