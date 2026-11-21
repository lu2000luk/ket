// Computed values for the browser (02 §11.2, §11.3): a lazy chunk behind `ket.computed`.
// `get` reads `GET /c/v1/values/{key}` (global) or `GET /c/v1/users/{me}/values?keys=` (`user`);
// `subscribe` reads `GET /c/v1/stream` as SSE over fetch (the token stays in a header, not the
// URL), sharing the flag stream's reader, and falls back to ETag polling every 60 s when
// streaming is unavailable or failed 3 times in a row. Callbacks fire once per new version.
import { openStream } from "./flags-stream.ts";
import type { ComputedOptions, KetPluginApi } from "./types.ts";
import { timeoutSignal, tm } from "./util.ts";

const POLL = 60_000;
type Cb<T> = (key: string, value: T | null, version: number) => void;
type Entry = { key: string; value?: unknown; version?: number | null };

const enc = encodeURIComponent;
const headers = (api: KetPluginApi): Record<string, string> => {
  const st = api.state();
  return {
    authorization: `Bearer ${st.key}`,
    ...(st.userToken ? { "ket-user-token": st.userToken } : {}),
  };
};
/** The app user to read for, null for global values, undefined when `user` is asked but unknown. */
const userOf = (api: KetPluginApi, c?: ComputedOptions) =>
  c?.user ? (api.state().appUserId ?? undefined) : null;

export async function get<T>(
  api: KetPluginApi,
  key: string,
  c?: ComputedOptions,
): Promise<T | null> {
  const u = userOf(api, c);
  if (u === undefined) return null;
  const path = u ? `users/${enc(u)}/values?keys=${enc(key)}` : `values/${enc(key)}`;
  const res = await fetch(`${api.state().host}/c/v1/${path}`, {
    headers: headers(api),
    signal: timeoutSignal(),
  });
  if (res.status === 404) return null;
  if (!res.ok) throw new Error(`computed read answered ${res.status}`);
  const j = await res.json();
  return ((u ? j.values?.[key]?.value : j.value) ?? null) as T | null;
}

export function subscribe<T>(
  api: KetPluginApi,
  keys: string[],
  cb: Cb<T>,
  c?: ComputedOptions,
): () => void {
  const u = userOf(api, c);
  if (u === undefined || !keys.length) return () => {};
  const host = api.state().host;
  const seen = new Map<string, number>();
  let etag = "";
  let pollT: ReturnType<typeof setTimeout> | undefined;
  // one poll loop: `active` says whether it should go on, `busy` that a poll is in flight
  let active = false;
  let busy = false;
  let closed = false;

  const deliver = (e: Entry) => {
    if (closed || !keys.includes(e.key)) return;
    const v = e.version ?? 0;
    if (seen.get(e.key) === v) return;
    seen.set(e.key, v);
    try {
      cb(e.key, (e.value ?? null) as T | null, v);
    } catch (err) {
      api.log("computed listener threw", err);
    }
  };

  const poll = async () => {
    pollT = undefined;
    busy = true;
    try {
      const h = { ...headers(api), ...(etag ? { "if-none-match": etag } : {}) };
      const res = u
        ? await fetch(`${host}/c/v1/users/${enc(u)}/values?keys=${keys.map(enc).join(",")}`, {
            headers: h,
            signal: timeoutSignal(),
          })
        : await fetch(`${host}/c/v1/values:batch_get`, {
            method: "POST",
            headers: { ...h, "content-type": "application/json" },
            body: JSON.stringify({ items: keys.map((key) => ({ key })) }),
            signal: timeoutSignal(),
          });
      if (res.ok) {
        etag = res.headers.get("etag") ?? "";
        const j = await res.json();
        const list: Entry[] = u
          ? Object.entries(j.values ?? {}).map(([key, e]) => ({ key, ...(e as object) }))
          : (j.items ?? []);
        for (const e of list) deliver(e);
      } else if (res.status !== 304) api.log(`computed poll answered ${res.status}`);
    } catch (e) {
      api.log("computed poll failed", e);
    }
    busy = false;
    if (active && !closed) pollT = tm(() => void poll(), POLL);
  };
  const polling = (on: boolean) => {
    active = on;
    if (on && !pollT && !busy) void poll();
    if (!on) {
      clearTimeout(pollT);
      pollT = undefined;
    }
  };

  const q = `keys=${keys.map(enc).join(",")}${u ? `&user=${enc(u)}` : ""}`;
  const stop = openStream({
    open: (signal) =>
      fetch(`${host}/c/v1/stream?${q}`, {
        headers: { ...headers(api), accept: "text/event-stream" },
        signal,
      }),
    data(ev, d) {
      if (ev === "value") {
        polling(false);
        deliver(d as unknown as Entry);
      } else if (ev === "error") {
        // Access failed (an expired token, a revoked key): the stream ended for good.
        api.log("computed stream error", d);
        stop();
        polling(true);
      }
    },
    down: (fails) => fails >= 3 && polling(true),
    log: api.log,
  });

  return () => {
    closed = true;
    stop();
    polling(false);
  };
}
