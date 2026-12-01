// The icon picker's data sets as a few lazy modules instead of thousands of files (owner item 3n):
//  - `virtual:lucide-icons`: every icon of the installed lucide-react as data (`{ nodes, aliases }`), read from its
//    per-icon files, drawn with lucide's `Icon` (one request in dev, one hashed chunk in a build);
//  - `virtual:emoji/<group>` and `virtual:emoji/tone-<1-5>`: the self-hosted Twemoji SVGs of one emoji group (base
//    emoji) or of one skin tone (every toned variant), keyed by file name.
// Hashed build chunks are served `immutable` (e2e/serve.mjs, the release's SPA plug).
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import type { Plugin } from "vite";
import { twemojiFile } from "./src/components/icons/emoji-file.ts";
import type { EmojiData } from "./src/components/icons/picker-model.ts";

const LUCIDE = "virtual:lucide-icons";
const EMOJI = "virtual:emoji/";
const here = dirname(fileURLToPath(import.meta.url));

export function iconSets(): Plugin {
  return {
    name: "ket-icon-sets",
    resolveId: (id) => (id === LUCIDE || id.startsWith(EMOJI) ? `\0${id}` : undefined),
    load(id) {
      if (id === `\0${LUCIDE}`) return `export default ${JSON.stringify(lucideSet())}`;
      if (id.startsWith(`\0${EMOJI}`))
        return `export default ${JSON.stringify(emojiChunk(id.slice(EMOJI.length + 1)))}`;
    },
  };
}

/** Canonical icons by kebab name (their `__iconData.node`), and alias files by the name they re-export. */
export function lucideSet(): { nodes: Record<string, unknown>; aliases: Record<string, string> } {
  const dir = join(dirname(createRequire(import.meta.url).resolve("lucide-react")), "../esm/icons");
  const nodes: Record<string, unknown> = {};
  const aliases: Record<string, string> = {};
  for (const f of readdirSync(dir).sort()) {
    if (!f.endsWith(".mjs") || f === "index.mjs") continue;
    const src = readFileSync(join(dir, f), "utf8");
    const data = /const __iconData = (\{[\s\S]*?\n\});/.exec(src);
    // a plain object literal of lucide's own build output
    if (data) nodes[f.slice(0, -4)] = new Function(`return ${data[1]}`)().node;
    else {
      const to = /export \{ default \} from '\.\/([a-z0-9-]+)\.mjs'/.exec(src);
      if (to) aliases[f.slice(0, -4)] = to[1];
    }
  }
  return { nodes, aliases };
}

/** The SVGs of one emoji chunk (a group's base emoji, or `tone-<n>`: every variant in skin tone n). */
export function emojiChunk(chunk: string): Record<string, string> {
  const data: EmojiData = JSON.parse(
    readFileSync(join(here, "src/components/icons/emoji-data.json"), "utf8"),
  );
  const tone = /^tone-([1-5])$/.exec(chunk);
  const emoji = tone
    ? data.flatMap(([, list]) => list.flatMap((e) => e[3]?.[Number(tone[1]) - 1] ?? []))
    : (data.find(([group]) => group === chunk)?.[1] ?? []).map((e) => e[0]);
  const out: Record<string, string> = {};
  for (const e of emoji) {
    const file = twemojiFile(e);
    const path = join(here, "public/emoji", `${file}.svg`);
    if (existsSync(path)) out[file] = readFileSync(path, "utf8");
  }
  return out;
}
