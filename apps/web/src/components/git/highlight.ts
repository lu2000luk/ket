// Syntax highlighting and Markdown for the repo browser (08 §13). Both load on first use as their own chunks:
// Monaco's colorizer (the editor's tokenizers, no editor instance) and marked + DOMPurify.

import { useEffect, useMemo, useState } from "react";
import { followKetTheme } from "@/components/editor/theme";

const LANGS: [RegExp, string][] = [
  [/\.(ts|mts|cts|tsx)$/, "typescript"],
  [/\.(js|mjs|cjs|jsx)$/, "javascript"],
  [/\.(json|lock)$/, "json"],
  [/\.(md|markdown)$/, "markdown"],
  [/\.(ex|exs)$/, "elixir"],
  [/\.(ya?ml)$/, "yaml"],
  [/\.(css|scss|less)$/, "css"],
  [/\.(html?|svg|xml)$/, "html"],
  [/\.(sh|bash)$/, "shell"],
  [/\.(sql)$/, "sql"],
  [/\.(py)$/, "python"],
  [/\.(rs)$/, "rust"],
  [/\.(go)$/, "go"],
  [/\.(toml|ini)$/, "ini"],
  [/(^|\/)Dockerfile$/, "dockerfile"],
];

export const languageFor = (path: string) =>
  LANGS.find(([re]) => re.test(path))?.[1] ?? "plaintext";

let watching = false;

const MAX_CHARS = 256 * 1024;
const MAX_LINES = 2000;

/**
 * The text Monaco should colorize, split on `\n` like the line table (a lone `\r` would make Monaco start a new
 * line and shift every row after it), or null when it is too big to colorize on the main thread.
 */
export function highlightable(text: string): string | null {
  if (text.length > MAX_CHARS) return null;
  const lines = text.split("\n");
  if (lines.length > MAX_LINES) return null;
  return lines.map((l) => l.replace(/\r/g, "")).join("\n");
}

/** One HTML string per line (Monaco escapes the text), or null for plain text. */
export async function highlightLines(text: string, path: string): Promise<string[] | null> {
  const lang = languageFor(path);
  const src = highlightable(text);
  if (lang === "plaintext" || src === null) return null;
  const monaco = await import("monaco-editor");
  if (!watching) {
    watching = true;
    // the token colours are one global stylesheet: the token theme, following the theme toggle
    followKetTheme(monaco);
  }
  const html = await monaco.editor.colorize(src, lang, { tabSize: 2 });
  return html.split("<br/>");
}

// relative, or http(s)/mailto; entities decoded (marked decodes them later) and control chars and whitespace
// dropped first, as browsers do when parsing a URL
const safeHref = (href: string) => {
  const ta = document.createElement("textarea");
  ta.innerHTML = href;
  // biome-ignore lint/suspicious/noControlCharactersInRegex: stripping them is the point
  const h = ta.value.replace(/[\u0000- ]/g, "").toLowerCase();
  return !/^[a-z][a-z0-9+.-]*:/.test(h) || /^(https?|mailto):/.test(h);
};

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

/**
 * Markdown rendered to sanitized HTML. Raw HTML in the source is shown as text, and DOMPurify then strips what is
 * left (e.g. `javascript:` links). shortcut: no inline HTML (GitHub allows a safe subset); allow DOMPurify's
 * defaults through if READMEs need `<details>` or `<img>` tags.
 */
export interface MarkdownLinks {
  /** the app URL of a link relative to the file (a repo path), or null to keep the link as written */
  link?: (href: string) => string | null;
  /** the repo path of a relative image, or null to keep it; the page loads it through git_blobs.get */
  image?: (href: string) => string | null;
  /** false: no images at all */
  images?: boolean;
  /** false: link text only, no links or images */
  links?: boolean;
}

type Renderer = [typeof import("marked"), typeof import("dompurify")];
let renderer: Renderer | undefined;

/** Fetches the renderer ahead of the text, so that the text is never shown as plain first. */
export const loadMarkdown = async (): Promise<Renderer> => {
  renderer ??= await Promise.all([import("marked"), import("dompurify")]);
  return renderer;
};

export const renderMarkdown = async (text: string, opts?: MarkdownLinks): Promise<string> =>
  toHtml(await loadMarkdown(), text, opts);

/** `text` as HTML: at once when the renderer is there, undefined until then, null when it cannot be rendered. */
export function useMarkdown(
  text: string,
  { links, images }: Pick<MarkdownLinks, "links" | "images">,
): string | null | undefined {
  const [state, setState] = useState<"loading" | "ready" | "failed">(
    renderer ? "ready" : "loading",
  );
  useEffect(() => {
    if (state !== "loading") return;
    let live = true;
    loadMarkdown().then(
      () => live && setState("ready"),
      () => live && setState("failed"),
    );
    return () => {
      live = false;
    };
  }, [state]);
  return useMemo(() => {
    if (state === "loading") return undefined;
    try {
      return renderer ? toHtml(renderer, text, { links, images }) : null;
    } catch {
      return null;
    }
  }, [state, text, links, images]);
}

function toHtml(
  [{ Marked }, { default: DOMPurify }]: Renderer,
  text: string,
  opts: MarkdownLinks = {},
): string {
  const md = new Marked({
    gfm: true,
    renderer: {
      html: ({ text }) => escapeHtml(text),
      // a repo image: no src until the page has its bytes (data-repo-path), so nothing is fetched from the URL
      image: ({ href, title, text }) => {
        const path = href ? opts.image?.(href) : null;
        if (path == null) return false;
        const tip = title ? ` title="${escapeHtml(title)}"` : "";
        return `<img data-repo-path="${escapeHtml(path)}" alt="${escapeHtml(text)}"${tip}>`;
      },
    },
    // also drop unsafe link schemes here, so safety does not rest on DOMPurify alone
    walkTokens: (tok) => {
      if ((tok.type === "link" || tok.type === "image") && !safeHref(tok.href)) tok.href = "";
      else if (tok.type === "link") tok.href = opts.link?.(tok.href) ?? tok.href;
    },
  });
  // links: false — model-written text (report narratives) shows link text only and no images, so nothing loads or leaks
  // images: false — the agent's text never loads remote images (07 §5.14: no exfiltration through image URLs)
  return DOMPurify.sanitize(
    md.parse(text, { async: false }),
    opts.links === false
      ? { FORBID_TAGS: ["a", "img"], KEEP_CONTENT: true }
      : opts.images === false
        ? { FORBID_TAGS: ["img"] }
        : {},
  );
}
