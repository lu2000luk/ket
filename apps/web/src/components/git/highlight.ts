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

/** One HTML string per line (Monaco escapes the text), or null for plain text. */
export async function highlightLines(text: string, path: string): Promise<string[] | null> {
  const lang = languageFor(path);
  if (lang === "plaintext") return null;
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
  const html = await monaco.editor.colorize(text, lang, { tabSize: 2 });
  return html.split("<br/>");
}

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

/**
 * Markdown rendered to sanitized HTML. Raw HTML in the source is shown as text, and DOMPurify then strips what is
 * left (e.g. `javascript:` links). shortcut: no inline HTML (GitHub allows a safe subset); allow DOMPurify's
 * defaults through if READMEs need `<details>` or `<img>` tags.
 */
export async function renderMarkdown(text: string): Promise<string> {
  const [{ Marked }, { default: DOMPurify }] = await Promise.all([
    import("marked"),
    import("dompurify"),
  ]);
  const md = new Marked({
    gfm: true,
    renderer: { html: ({ text }) => escapeHtml(text) },
  });
  return DOMPurify.sanitize(await md.parse(text));
}
