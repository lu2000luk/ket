// `docs_read` with `section` (30 §10.1): the part of a page's markdown under one heading, up to the next heading of
// the same or a higher level. The section is named by its anchor (GitHub's slugs, as the site's heading ids and
// `rehype-slug` make them, duplicates numbered `-1`, `-2`), by `Ket.Docs`'s simpler slug, or by the heading text.

const FENCE = /^\s*(`{3,}|~{3,})/;
const HEADING = /^(#{1,6})\s+(.+?)\s*#*\s*$/;

/** The heading's plain text: links, code spans and emphasis markers removed. */
const plain = (md: string) =>
  md
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/`([^`]*)`/g, "$1")
    .replace(/(\*\*|__|\*)(.+?)\1/g, "$2")
    .replace(/<[^>]+>/g, "")
    .trim();

/** GitHub's heading slug (github-slugger): lower case, punctuation and symbols dropped, spaces to dashes. */
export const githubSlug = (text: string) =>
  text
    .toLowerCase()
    .replace(/[^\p{L}\p{M}\p{N}\p{Pc} -]/gu, "")
    .replace(/ /g, "-");

// `Ket.Docs`'s slug (docs.read on an instance)
const ketSlug = (s: string) =>
  s
    .toLowerCase()
    .replace(/^#+/, "")
    .replace(/[^a-z0-9 _-]/g, "")
    .trim()
    .replace(/ /g, "-");

/** The section's markdown and its anchor, or null when no heading matches. */
export function cutSection(
  md: string,
  section: string,
): { markdown: string; anchor: string } | null {
  const want = section.trim().replace(/^#/, "");
  const lower = want.toLowerCase();
  const lines = md.split("\n");
  const heads: { line: number; level: number; anchor: string; text: string }[] = [];
  const used = new Map<string, number>();
  let fence: string | null = null;
  lines.forEach((l, i) => {
    const f = FENCE.exec(l);
    if (f) {
      if (!fence) fence = f[1];
      else if (f[1][0] === fence[0] && f[1].length >= fence.length) fence = null;
      return;
    }
    if (fence) return;
    const h = HEADING.exec(l);
    if (!h) return;
    const text = plain(h[2]);
    const base = githubSlug(text);
    const n = used.get(base) ?? 0;
    used.set(base, n + 1);
    heads.push({ line: i, level: h[1].length, anchor: n ? `${base}-${n}` : base, text });
  });
  const at =
    heads.find((h) => h.anchor === lower) ??
    heads.find((h) => ketSlug(h.text) === ketSlug(want)) ??
    heads.find((h) => h.text.toLowerCase() === lower);
  if (!at) return null;
  const end = heads.find((h) => h.line > at.line && h.level <= at.level)?.line ?? lines.length;
  return { markdown: `${lines.slice(at.line, end).join("\n").trimEnd()}\n`, anchor: at.anchor };
}
