// Build-time highlighting (30 §7 "Code"): shiki with one theme whose colors are CSS variables mapped onto the
// DESIGN.md syntax tokens, so one render serves light and dark and nothing highlights in the browser.
import { bundledLanguages, bundledLanguagesAlias, createHighlighter } from "shiki";

type ShikiHighlighter = Awaited<ReturnType<typeof createHighlighter>>;

const v = (name: string) => `var(--code-${name})`;

const THEME = {
  name: "ket",
  type: "light" as const,
  fg: v("fg"),
  bg: "transparent",
  colors: { "editor.foreground": v("fg"), "editor.background": "transparent" },
  settings: [
    { settings: { foreground: v("fg"), background: "transparent" } },
    {
      scope: ["comment", "punctuation.definition.comment"],
      settings: { foreground: v("comment") },
    },
    {
      scope: [
        "keyword",
        "storage",
        "storage.type",
        "keyword.control",
        "entity.name.tag",
        "support.type.property-name",
        "meta.object-literal.key",
        "variable.other.property.ts",
        "entity.name.section",
        "markup.heading",
      ],
      settings: { foreground: v("key") },
    },
    { scope: ["keyword.operator", "punctuation"], settings: { foreground: v("fg") } },
    {
      scope: ["string", "string.quoted", "markup.inline.raw"],
      settings: { foreground: v("string") },
    },
    {
      scope: [
        "constant.numeric",
        "entity.name.function",
        "support.function",
        "entity.other.attribute-name",
      ],
      settings: { foreground: v("number") },
    },
    {
      scope: [
        "constant.language",
        "support.constant",
        "constant.other",
        "entity.name.type",
        "support.type",
        "support.class",
      ],
      settings: { foreground: v("type") },
    },
  ],
};

export const PLAIN = new Set(["", "text", "txt", "plain", "plaintext", "console", "output"]);

/** Whether shiki ships a grammar for `lang` (or an alias of one). */
export const known = (lang: string) => lang in bundledLanguages || lang in bundledLanguagesAlias;

export interface Highlighter {
  /** The `<pre>` HAST of `code`; `lines` are 1-based lines to mark. Unknown languages render as plain text. */
  pre(code: string, lang: string, lines: Set<number>): unknown;
}

/** A highlighter with the given languages loaded (unknown ones are skipped). */
export async function makeHighlighter(langs: Iterable<string>): Promise<Highlighter> {
  const load = [...new Set(langs)].filter((l) => !PLAIN.has(l) && known(l));
  const h: ShikiHighlighter = await createHighlighter({ themes: [THEME], langs: load });
  const loaded = new Set(h.getLoadedLanguages());
  return {
    pre(code, lang, lines) {
      const use = loaded.has(lang) ? lang : "text";
      const root = h.codeToHast(code.replace(/\n$/, ""), {
        lang: use,
        theme: "ket",
        transformers: [
          {
            pre(node) {
              // the frame (figure) owns background and color; tabindex stays for keyboard scrolling
              delete node.properties.style;
              node.properties.class = "shiki";
            },
            // a class per color instead of a style per token; text in the plain color needs no element
            line(node, line) {
              node.children = node.children.flatMap((token) => {
                if (token.type !== "element") return [token];
                const color =
                  /--code-(\w+)/.exec(String(token.properties.style ?? ""))?.[1] ?? "fg";
                if (color === "fg") return token.children;
                token.properties = { class: `c-${color[0]}` };
                return [token];
              });
              if (lines.has(line)) this.addClassToHast(node, "hl");
            },
          },
        ],
      });
      return root.children[0];
    },
  };
}

/** `{1,3-5}` in a fence's info string → the line set. */
export function lineMarks(meta: string): Set<number> {
  const out = new Set<number>();
  const m = /\{([\d,\s-]+)\}/.exec(meta);
  if (!m) return out;
  for (const part of m[1].split(",")) {
    const [a, b] = part.trim().split("-").map(Number);
    if (!Number.isInteger(a)) continue;
    for (let i = a; i <= (Number.isInteger(b) ? b : a) && i - a < 10_000; i++) out.add(i);
  }
  return out;
}
