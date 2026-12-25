// Monaco themed to the design tokens (DESIGN.md "Code and logs"): the colors are read from the CSS variables of
// `styles.css` at the moment the theme applies, so the editor follows light and dark (and any token change) with the
// same surfaces, borders, accent and semantic colors as the rest of the dashboard. One theme name, redefined on
// every switch. Imported by the lazy Monaco chunks only.
import type * as Monaco from "monaco-editor";
import { toRgb } from "@/lib/utils";

export const KET_THEME = "ket";

const isDark = () => document.documentElement.classList.contains("dark");

/**
 * A token as the plain `#rrggbb` Monaco needs: the tokens are oklch and color-mix, some translucent (those are laid
 * over `under`). The fallback when the browser cannot resolve it.
 */
function token(name: string, fallback: string, under: string): string {
  const v = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
  if (/^#[0-9a-f]{6}$/i.test(v)) return v;
  const rgb = toRgb(v);
  if (!rgb.startsWith("rgb")) return fallback;
  const [r, g, b, a = 1] = (rgb.match(/[\d.]+/g) ?? []).map(Number);
  const mix = [r, g, b].map((c, i) => {
    const below = Number.parseInt(under.slice(1 + i * 2, 3 + i * 2), 16);
    return Math.round(c * a + below * (1 - a));
  });
  return `#${mix.map((c) => c.toString(16).padStart(2, "0")).join("")}`;
}

/** The theme data for the current mode (exported for the unit test). */
export function ketTheme(dark: boolean): Monaco.editor.IStandaloneThemeData {
  const plain = dark ? "#111113" : "#fcfcfd";
  const bg = token("--card", plain, plain);
  const c = (name: string, light: string, darkFallback: string) =>
    token(name, dark ? darkFallback : light, bg);
  const fg = c("--foreground", "#18181b", "#ededef");
  const muted = c("--gray-900", "#62626b", "#a0a0a9");
  const faint = c("--gray-600", "#85858e", "#6b6b75");
  const line = c("--gray-200", "#f6f6f7", "#18181b");
  const border = c("--gray-400", "#e6e6e9", "#2c2c31");
  const strong = c("--gray-500", "#d6d6db", "#3a3a41");
  const brand = c("--brand", "#5b5bd6", "#615fd6");
  const brandText = c("--brand-text", "#4f4fc4", "#a4a6ff");
  const ok = c("--success", "#16a34a", "#22c55e");
  const bad = c("--destructive", "#dc2626", "#ef4444");
  const warn = c("--warning", "#d97706", "#f59e0b");
  const info = c("--info", "#2f7be6", "#3b82f6");
  const popover = c("--popover", "#ffffff", "#18181b");
  // syntax: the fixed chart palette (same order in both modes), brand for keywords
  const str = c("--chart-2", "#0d9488", "#0d9488");
  const num = c("--chart-3", "#d97706", "#d97706");
  const type = c("--chart-6", "#0891b2", "#0891b2");
  const fn = c("--chart-8", "#9333ea", "#9333ea");
  const hex = (v: string) => v.slice(1);
  const kw = dark ? brandText : brand;

  return {
    base: dark ? "vs-dark" : "vs",
    inherit: true,
    rules: [
      { token: "", foreground: hex(fg) },
      { token: "comment", foreground: hex(muted), fontStyle: "italic" },
      { token: "keyword", foreground: hex(kw) },
      { token: "string", foreground: hex(str) },
      { token: "string.key.json", foreground: hex(fg) },
      { token: "string.value.json", foreground: hex(str) },
      { token: "number", foreground: hex(num) },
      { token: "type", foreground: hex(type) },
      { token: "type.identifier", foreground: hex(type) },
      { token: "identifier.function", foreground: hex(fn) },
      { token: "delimiter", foreground: hex(muted) },
      { token: "operator", foreground: hex(muted) },
      { token: "regexp", foreground: hex(num) },
    ],
    colors: {
      "editor.background": bg,
      "editor.foreground": fg,
      "editorLineNumber.foreground": faint,
      "editorLineNumber.activeForeground": muted,
      "editor.lineHighlightBackground": line,
      "editor.lineHighlightBorder": line,
      "editor.selectionBackground": `${brand}40`,
      "editor.inactiveSelectionBackground": `${brand}24`,
      "editor.selectionHighlightBackground": `${brand}1f`,
      "editor.wordHighlightBackground": `${brand}1a`,
      "editor.findMatchBackground": `${warn}59`,
      "editor.findMatchHighlightBackground": `${warn}2e`,
      "editorCursor.foreground": brand,
      "editorIndentGuide.background1": border,
      "editorIndentGuide.activeBackground1": strong,
      "editorWhitespace.foreground": border,
      "editorBracketMatch.background": `${brand}1f`,
      "editorBracketMatch.border": `${brand}80`,
      "editorGutter.background": bg,
      "editorWidget.background": popover,
      "editorWidget.border": border,
      "editorSuggestWidget.background": popover,
      "editorSuggestWidget.border": border,
      "editorSuggestWidget.selectedBackground": line,
      "editorHoverWidget.background": popover,
      "editorHoverWidget.border": border,
      "editorError.foreground": bad,
      "editorWarning.foreground": warn,
      "editorInfo.foreground": info,
      "editorOverviewRuler.border": border,
      "scrollbarSlider.background": `${strong}99`,
      "scrollbarSlider.hoverBackground": strong,
      "scrollbarSlider.activeBackground": faint,
      focusBorder: brand,
      "input.background": bg,
      "input.border": border,
      "diffEditor.insertedTextBackground": `${ok}33`,
      "diffEditor.removedTextBackground": `${bad}33`,
      "diffEditor.insertedLineBackground": `${ok}17`,
      "diffEditor.removedLineBackground": `${bad}17`,
      "diffEditor.border": border,
      "diffEditorGutter.insertedLineBackground": `${ok}26`,
      "diffEditorGutter.removedLineBackground": `${bad}26`,
    },
  };
}

/** Defines the `ket` theme from the current tokens and applies it. */
export function applyKetTheme(monaco: typeof Monaco) {
  monaco.editor.defineTheme(KET_THEME, ketTheme(isDark()));
  monaco.editor.setTheme(KET_THEME);
}

/**
 * Applies the theme now and again whenever the app flips the `dark` class on <html> (account appearance, OS
 * change); returns the cleanup.
 */
export function followKetTheme(monaco: typeof Monaco): () => void {
  applyKetTheme(monaco);
  const observer = new MutationObserver(() => applyKetTheme(monaco));
  observer.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
  return () => observer.disconnect();
}

/** Editor options shared by every Monaco in the dashboard (mono 12/18 from the type scale, no minimap). */
export const EDITOR_OPTIONS = {
  automaticLayout: true,
  minimap: { enabled: false },
  fontSize: 12,
  lineHeight: 18,
  fontFamily: '"Geist Mono Variable", ui-monospace, "SFMono-Regular", Menlo, monospace',
  scrollBeyondLastLine: false,
  renderLineHighlight: "all",
  padding: { top: 8, bottom: 8 },
  scrollbar: { verticalScrollbarSize: 10, horizontalScrollbarSize: 10, useShadows: false },
  overviewRulerBorder: false,
  hideCursorInOverviewRuler: true,
  fixedOverflowWidgets: true,
} as const satisfies Monaco.editor.IStandaloneEditorConstructionOptions;
