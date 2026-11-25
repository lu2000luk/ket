// Syntax highlighting and Markdown for the repo browser (08 §13). Both load on first use as their own chunks:
// Monaco's colorizer (the editor's tokenizers, no editor instance) and marked + DOMPurify.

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

const themeNow = () => (document.documentElement.classList.contains("dark") ? "vs-dark" : "vs");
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
  monaco.editor.setTheme(themeNow());
  if (!watching) {
    watching = true;
    // the token colours are one global stylesheet: follow the theme toggle (the `dark` class on <html>)
    new MutationObserver(() => monaco.editor.setTheme(themeNow())).observe(
      document.documentElement,
      {
        attributes: true,
        attributeFilter: ["class"],
      },
    );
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
export async function renderMarkdown(text: string, noLinks = false): Promise<string> {
  const [{ Marked }, { default: DOMPurify }] = await Promise.all([
    import("marked"),
    import("dompurify"),
  ]);
  const md = new Marked({
    gfm: true,
    renderer: { html: ({ text }) => escapeHtml(text) },
    // also drop unsafe link schemes here, so safety does not rest on DOMPurify alone
    walkTokens: (tok) => {
      if ((tok.type === "link" || tok.type === "image") && !safeHref(tok.href)) tok.href = "";
    },
  });
  // noLinks: model-written text (report narratives) shows link text only and no images, so nothing loads or leaks
  return DOMPurify.sanitize(
    await md.parse(text),
    noLinks ? { FORBID_TAGS: ["a", "img"], KEEP_CONTENT: true } : {},
  );
}
