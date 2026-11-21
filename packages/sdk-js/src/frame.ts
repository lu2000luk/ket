import { type Codec, compress, encodeBody, encodeFrame, type KpkEvent, markRetry } from "@ket/wire";
import type { Frame } from "./store.ts";
import { deriveUuid } from "./util.ts";

// SDK_SPEC.md §2: uncompressed body 4 MiB, compressed 1 MiB, 65,536 STRINGS entries per batch.
const MAX_BODY = 4 * 1024 * 1024;
const MAX_DATA = 1024 * 1024;
const MAX_STRINGS = 65_536;
/** Bodies under 4 KiB go uncompressed (SDK_SPEC.md §3.6). */
const COMPRESS_OVER = 4096;

/** A compressor for codecs 1-3. The default is deflate-raw through `CompressionStream`. */
export type Zip = (body: Uint8Array) => Promise<[Codec, Uint8Array]>;

export type Identity = { app_user_id: string; token: string }[];

/** The STRINGS count: the section follows the 8-byte base_ts as `type, len, count` varints. */
function stringCount(body: Uint8Array): number {
  let p = 9;
  const uv = () => {
    let n = 0;
    for (let s = 1; ; s *= 128) {
      const b = body[p++];
      n += (b & 127) * s;
      if (b < 128) return n;
    }
  };
  uv();
  return uv();
}

export interface BuildOptions {
  id: string;
  identity: Identity;
  stats: Record<string, number> | null;
  now: number;
  /** Allow compression; false forces codec 0 (a 415, or no compressor). */
  deflate: boolean;
  zip?: Zip;
}

/** The frame for `events`, or "big" when a limit says the batch has to be split. */
export async function buildFrame(
  events: KpkEvent[],
  o: BuildOptions,
): Promise<{ frame: Frame; droppedValues: number } | "big"> {
  const report = { dropped_values: 0 };
  const body = encodeBody(
    {
      events,
      ...(o.identity.length ? { identity: o.identity } : {}),
      ...(o.stats ? { sdk_stats: o.stats } : {}),
    },
    report,
  );
  if (body.length > MAX_BODY || stringCount(body) > MAX_STRINGS) return "big";
  let codec: Codec = 0;
  let data: Uint8Array | undefined;
  const zip =
    o.zip ??
    (typeof CompressionStream !== "undefined"
      ? async (b: Uint8Array): Promise<[Codec, Uint8Array]> => [1, await compress(b, "deflate-raw")]
      : undefined);
  if (o.deflate && zip && body.length >= COMPRESS_OVER) {
    try {
      const z = await zip(body);
      if (z[1].length < body.length) [codec, data] = z;
    } catch {
      // No usable compressor: send the body as it is.
    }
  }
  if ((data ?? body).length > MAX_DATA) return "big";
  const bytes = encodeFrame(body, {
    batchId: o.id,
    sentAt: o.now,
    eventCount: events.length,
    codec,
    data,
  });
  const frame: Frame = {
    id: o.id,
    created: o.now,
    events,
    bytes,
    codec,
    stats: o.stats,
  };
  return { frame, droppedValues: report.dropped_values };
}

/** Every event with an explicit uuid: its own, else the one the server derives (SPEC.md §8). */
export const withUuids = (events: KpkEvent[], batchId: string): KpkEvent[] =>
  events.map((e, i) => ({ ...e, uuid: e.uuid ?? deriveUuid(e.ts, batchId, i) }));

/**
 * The JSON fallback body (`wire: "json"`, 02 §5.2); a retry is the same bytes up to `sent_at`.
 * It has one `user_token`, so the sender splits batches of two identified users.
 */
export function jsonBody(f: Frame, now: number, token?: string): string {
  return JSON.stringify({
    batch_id: f.id,
    sent_at: new Date(now).toISOString(),
    ...(token ? { user_token: token } : {}),
    events: withUuids(f.events, f.id),
    ...(f.stats ? { sdk_stats: f.stats } : {}),
  });
}

/** Patches `sent_at_ms` of a frame in place; `retry` also sets the RETRY flag (SPEC.md §8). */
export function stamp(bytes: Uint8Array, now: number, retry: boolean) {
  if (retry) return markRetry(bytes, now);
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  v.setUint32(24, now % 2 ** 32, true);
  v.setUint32(28, Math.floor(now / 2 ** 32), true);
}
