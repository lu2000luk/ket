// Vendors the emoji the icon picker offers (owner item 3n), so a self-hosted install never calls a CDN:
//   - public/emoji/<codepoints>.svg: the Twemoji graphics of jdecked/twemoji v17.0.3 (CC-BY 4.0, see
//     public/emoji/LICENSE-GRAPHICS.txt), only the emoji in the data set below (uniform skin tones, no mixed-tone pairs);
//   - src/components/icons/emoji-data.json: emojibase-data 17.0.0 (MIT), English labels and tags, by group, loaded
//     lazily by the picker.
// Run after extracting the two pinned tarballs (https://codeload.github.com/jdecked/twemoji/tar.gz/refs/tags/v17.0.3
// and https://registry.npmjs.org/emojibase-data/-/emojibase-data-17.0.0.tgz):
//   node scripts/vendor-emoji.mjs <twemoji-17.0.3 dir> <emojibase-data package dir>
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { twemojiFile } from "../src/components/icons/emoji-file.ts";

const [tw, eb] = process.argv.slice(2);
if (!tw || !eb)
  throw new Error("usage: node scripts/vendor-emoji.mjs <twemoji dir> <emojibase-data dir>");
const svgDir = join(tw, "assets/svg");
const data = JSON.parse(readFileSync(join(eb, "en/data.json"), "utf8"));
const groups = JSON.parse(readFileSync(join(eb, "en/messages.json"), "utf8")).groups;

const out = "public/emoji";
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
const have = new Set(readdirSync(svgDir));
const copy = (char) => {
  const f = `${twemojiFile(char)}.svg`;
  if (!have.has(f)) return false;
  copyFileSync(join(svgDir, f), join(out, f));
  return true;
};

// [group key, [[char, label, tags, skins?]]]; component (2) and ungrouped regional indicators are left out
const byGroup = new Map(groups.filter((g) => g.key !== "component").map((g) => [g.order, []]));
let n = 0;
for (const e of [...data].sort((a, b) => (a.order ?? 0) - (b.order ?? 0))) {
  const list = byGroup.get(e.group);
  if (!list || !copy(e.emoji)) continue;
  const row = [e.emoji, e.label, (e.tags ?? []).join(" ")];
  const skins = (e.skins ?? [])
    .filter((s) => typeof s.tone === "number")
    .sort((a, b) => a.tone - b.tone);
  if (skins.length === 5 && skins.every((s) => copy(s.emoji))) row.push(skins.map((s) => s.emoji));
  list.push(row);
  n++;
}
const json = groups.filter((g) => byGroup.has(g.order)).map((g) => [g.key, byGroup.get(g.order)]);
writeFileSync("src/components/icons/emoji-data.json", JSON.stringify(json));
copyFileSync(join(tw, "LICENSE-GRAPHICS"), join(out, "LICENSE-GRAPHICS.txt"));
if (!existsSync(join(out, "LICENSE-GRAPHICS.txt"))) throw new Error("license not copied");
console.log(`${n} emoji, ${readdirSync(out).length - 1} svg files`);
