// The picker's emoji images (owner item 3n): the Twemoji SVGs come in chunks (icon-sets.ts: one per group, one per
// skin tone), each loaded when one of its emoji first shows, and drawn as data URLs. One request per chunk instead of
// one per emoji, and the chunks are hashed build assets, cached for good.
import { twemojiFile } from "./emoji-file";
import type { EmojiData } from "./picker-model";

/** Loads one chunk: its SVGs by Twemoji file name. */
export type ChunkLoader = (chunk: string) => Promise<Record<string, string>>;

export interface EmojiStore {
  /** The emoji's data URL; undefined while its chunk loads (or before `ensure`), null when no chunk has it. */
  get(emoji: string): string | null | undefined;
  /** Starts loading the emoji's chunk (once; a failed load leaves its emoji to the per-file URLs). */
  ensure(emoji: string): void;
  subscribe(listener: () => void): () => void;
}

/** The chunk of each emoji of `data`: its group, or `tone-<n>` for a variant in skin tone n. */
export function chunkMap(data: EmojiData): Map<string, string> {
  const m = new Map<string, string>();
  for (const [group, list] of data)
    for (const e of list) {
      m.set(twemojiFile(e[0]), group);
      for (const [i, v] of (e[3] ?? []).entries()) m.set(twemojiFile(v), `tone-${i + 1}`);
    }
  return m;
}

export function emojiStore(data: EmojiData, load: ChunkLoader): EmojiStore {
  const chunkOf = chunkMap(data);
  const chunks = new Map<string, Record<string, string>>();
  const started = new Set<string>();
  const urls = new Map<string, string>();
  const listeners = new Set<() => void>();
  const done = (chunk: string, svgs: Record<string, string>) => {
    chunks.set(chunk, svgs);
    for (const l of listeners) l();
  };
  return {
    get(emoji) {
      const file = twemojiFile(emoji);
      const svgs = chunks.get(chunkOf.get(file) ?? "");
      if (!chunkOf.has(file)) return null;
      if (!svgs) return undefined;
      if (!Object.hasOwn(svgs, file)) return null;
      let url = urls.get(file);
      if (!url) {
        url = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svgs[file])}`;
        urls.set(file, url);
      }
      return url;
    },
    ensure(emoji) {
      const chunk = chunkOf.get(twemojiFile(emoji));
      if (!chunk || started.has(chunk)) return;
      started.add(chunk);
      load(chunk).then(
        (svgs) => done(chunk, svgs),
        () => done(chunk, {}),
      );
    },
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}
