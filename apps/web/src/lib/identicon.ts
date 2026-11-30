// Generated icons (DESIGN.md "Avatars and entity icons"): DiceBear's "glass" style, rendered locally (never the HTTP
// API) into an SVG data URI, seeded by the entity's name so the same name always gets the same icon. The style module
// loads lazily (off the initial chunk); results are memoized per seed and size in a small LRU.
import { useEffect, useState } from "react";

type Render = (seed: string, size: number) => string;

let render: Render | null = null;
let loading: Promise<Render> | null = null;

const LIMIT = 200;
const cache = new Map<string, string>();

/** Trimmed and lowercased: "Ada Lovelace " and "ada lovelace" share one icon. */
export const normalizeSeed = (seed: string) => seed.trim().toLowerCase();

/** Up to `n` initials (code points, so emoji stay whole); "?" when nothing is left. The accessible text of an icon. */
export const initialsOf = (text: string, n = 2) =>
  text
    .split(/[\s@.]+/)
    .filter(Boolean)
    .slice(0, n)
    .map((w) => (Array.from(w)[0] ?? "").toUpperCase())
    .join("") || "?";

/** The seed of a person: display name, else email, else id. */
export const personSeed = (p: {
  name?: string | null;
  email?: string | null;
  id?: string | null;
}) => normalizeSeed(p.name?.trim() || p.email?.trim() || p.id || "");

export function loadIdenticons(): Promise<Render> {
  loading ??= Promise.all([import("@dicebear/core"), import("@dicebear/glass")]).then(
    ([core, glass]) => {
      render = (seed, size) => core.createAvatar(glass, { seed, size }).toDataUri();
      return render;
    },
  );
  return loading;
}

/** The data URI for a seed at a size, from the LRU when present. Needs `loadIdenticons()` first. */
export function identicon(seed: string, size: number, draw: Render | null = render): string | null {
  if (!draw) return null;
  const key = `${size}:${normalizeSeed(seed)}`;
  const hit = cache.get(key);
  if (hit !== undefined) {
    // refresh: a Map iterates in insertion order, so the first key is the least recently used
    cache.delete(key);
    cache.set(key, hit);
    return hit;
  }
  const uri = draw(normalizeSeed(seed), size);
  cache.set(key, uri);
  if (cache.size > LIMIT) cache.delete(cache.keys().next().value as string);
  return uri;
}

/** The icon for `seed` once the style module is loaded (null until then, and for an empty seed). */
export function useIdenticon(seed: string | null | undefined, size: number): string | null {
  const s = seed ? normalizeSeed(seed) : "";
  const [uri, setUri] = useState(() => (s ? identicon(s, size) : null));
  useEffect(() => {
    if (!s) {
      setUri(null);
      return;
    }
    let live = true;
    void loadIdenticons().then((draw) => {
      if (live) setUri(identicon(s, size, draw));
    });
    return () => {
      live = false;
    };
  }, [s, size]);
  return uri;
}
