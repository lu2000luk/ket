// The UI Kit item editor's Monaco (19 §13.3): TSX/HTML/CSS/JSON with the `@ket/ui-kit` types, a JSX shim for
// Preact and React, and Tailwind class completion inside class strings (the kit's `ket-*` look tokens first). The
// TS defaults are global to Monaco, so this editor sets its compiler options while it is mounted and restores the
// scripts editor's when it goes. This module is the lazy chunk (./editor-loader).
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import CssWorker from "monaco-editor/language/css/css.worker?worker";
import HtmlWorker from "monaco-editor/language/html/html.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import TsWorker from "monaco-editor/language/typescript/ts.worker?worker";
import { useEffect, useRef } from "react";
import { EDITOR_OPTIONS, followKetTheme, KET_THEME } from "@/components/editor/theme";
import { languageOf } from "@/lib/ui-kit";
import kitTypes from "../../../../../server/priv/ui_kit/ket-ui-kit/index.d.ts?raw";
import type { UiCodeEditorProps } from "./editor-loader";

(self as unknown as { MonacoEnvironment: monaco.Environment }).MonacoEnvironment = {
  getWorker: (_id, label) =>
    label === "typescript" || label === "javascript"
      ? new TsWorker()
      : label === "json"
        ? new JsonWorker()
        : label === "css"
          ? new CssWorker()
          : label === "html"
            ? new HtmlWorker()
            : new EditorWorker(),
};

const ROOT = "uikit";
const ts = monaco.typescript;

// imports a UI may use (19 §4): the runtimes and vendored packages type as `any`; JSX elements take any props
const SHIM = `declare module "preact";
declare module "preact/*";
declare module "react";
declare module "react/*";
declare module "react-dom";
declare module "react-dom/*";
declare module "*.css";
declare module "*.svg" { const url: string; export default url; }
declare module "*.png" { const url: string; export default url; }
declare module "*.jpg" { const url: string; export default url; }
declare module "*.webp" { const url: string; export default url; }
declare namespace JSX {
  interface Element {}
  interface IntrinsicElements { [name: string]: any }
  interface ElementChildrenAttribute { children: {} }
}
`;

/** Sets the TSX options and the kit types while an item editor is mounted; returns the undo. */
function applyKitDefaults() {
  const d = ts.typescriptDefaults;
  const before = d.getCompilerOptions();
  d.setCompilerOptions({
    ...before,
    target: ts.ScriptTarget.ES2020,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.NodeJs,
    lib: ["es2023", "dom", "dom.iterable"],
    jsx: ts.JsxEmit.Preserve,
    strict: true,
    noEmit: true,
    allowNonTsExtensions: true,
  });
  const libs = [
    // resolved by the bare import through node_modules (the d.ts has `declare` members, so it cannot be wrapped)
    d.addExtraLib(kitTypes, "file:///node_modules/@ket/ui-kit/index.d.ts"),
    d.addExtraLib(SHIM, "file:///node_modules/@ket/ui-kit-shim.d.ts"),
  ];
  return () => {
    for (const l of libs) l.dispose();
    d.setCompilerOptions(before);
  };
}

// --- Tailwind completion ------------------------------------------------------------------------------------

const TOKENS = ["surface", "fg", "muted", "border", "line", "accent", "accent-fg", "error"];
const SCALE = [
  "0",
  "px",
  "0.5",
  "1",
  "1.5",
  "2",
  "2.5",
  "3",
  "4",
  "5",
  "6",
  "8",
  "10",
  "12",
  "16",
  "20",
  "24",
];
const SIZES = [...SCALE, "auto", "full", "fit", "min", "max", "screen", "1/2", "1/3", "2/3"];
const SPACE = [
  "p",
  "px",
  "py",
  "pt",
  "pe",
  "pb",
  "ps",
  "m",
  "mx",
  "my",
  "mt",
  "me",
  "mb",
  "ms",
  "gap",
  "gap-x",
  "gap-y",
  "space-x",
  "space-y",
  "inset",
  "top",
  "end",
  "bottom",
  "start",
];
const BOX = ["w", "h", "size", "min-w", "min-h", "max-w", "max-h"];
const PLAIN = `flex inline-flex grid inline-grid block inline-block hidden contents flex-col flex-row flex-wrap flex-1 flex-none grow shrink-0
items-start items-center items-end items-stretch justify-start justify-center justify-end justify-between self-center place-items-center
relative absolute fixed sticky overflow-hidden overflow-auto truncate break-words whitespace-nowrap text-start text-center text-end
text-xs text-sm text-base text-lg text-xl text-2xl font-normal font-medium font-semibold font-bold uppercase tracking-wide tabular-nums leading-tight leading-snug leading-relaxed
rounded-ket rounded-none rounded-sm rounded-md rounded-lg rounded-xl rounded-2xl rounded-3xl rounded-full border border-0 border-2 border-t border-b ring-1 ring-2
shadow-sm shadow shadow-md shadow-lg shadow-xl backdrop-blur backdrop-blur-xl opacity-0 opacity-50 opacity-70 opacity-80 opacity-100
transition transition-colors transition-transform duration-150 duration-200 ease-out ease-in-out active:scale-95 hover:opacity-80
cursor-pointer select-none pointer-events-none sr-only not-sr-only z-10 z-50 aspect-square aspect-video
focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent disabled:opacity-50 aria-pressed:bg-ket-accent aria-pressed:text-ket-accent-fg
motion-reduce:transition-none rtl:space-x-reverse`;

/** Every suggested class: the look tokens first, then the common utilities (shortcut: a fixed list, not the
 *  item's Tailwind config; derive from the compile's Tailwind once it reports its candidates). */
export const TAILWIND_CLASSES: string[] = [
  ...["bg", "text", "border", "ring", "outline", "fill", "stroke", "placeholder:text"].flatMap(
    (p) => TOKENS.map((c) => `${p}-ket-${c}`),
  ),
  ...SPACE.flatMap((p) => SCALE.map((v) => `${p}-${v}`)),
  ...BOX.flatMap((p) => SIZES.map((v) => `${p}-${v}`)),
  ...PLAIN.split(/\s+/),
];

/** The class-string prefix at `offset`, when the cursor is inside `class="…"`, `className="…"` or `cn(…)`. */
export function classPrefix(textBefore: string): string | null {
  const m = /(?:class(?:Name)?\s*=\s*\{?\s*["'`]|cn\([^)]*["'`])([^"'`]*)$/.exec(textBefore);
  if (!m) return null;
  return m[1].split(/\s/).pop() ?? "";
}

let provider: monaco.IDisposable | null = null;
let users = 0;
function retainTailwindCompletion() {
  users++;
  if (!provider) {
    const reg = (lang: string) =>
      monaco.languages.registerCompletionItemProvider(lang, {
        triggerCharacters: [" ", '"', "'", "`", "-", ":"],
        provideCompletionItems(model, pos) {
          if (!model.uri.path.startsWith(`/${ROOT}/`)) return { suggestions: [] };
          const before = model.getValueInRange({
            startLineNumber: Math.max(1, pos.lineNumber - 5),
            startColumn: 1,
            endLineNumber: pos.lineNumber,
            endColumn: pos.column,
          });
          const prefix = classPrefix(before);
          if (prefix === null) return { suggestions: [] };
          const range = new monaco.Range(
            pos.lineNumber,
            pos.column - prefix.length,
            pos.lineNumber,
            pos.column,
          );
          return {
            suggestions: TAILWIND_CLASSES.filter((c) => c.startsWith(prefix)).map((c, i) => ({
              label: c,
              kind: monaco.languages.CompletionItemKind.Constant,
              insertText: c,
              range,
              sortText: String(i).padStart(5, "0"),
            })),
          };
        },
      });
    const subs = [reg("typescript"), reg("html")];
    provider = {
      dispose: () => {
        for (const s of subs) s.dispose();
      },
    };
  }
  return () => {
    if (--users === 0) {
      provider?.dispose();
      provider = null;
    }
  };
}

// --- the editor ---------------------------------------------------------------------------------------------

const uriOf = (root: string, path: string) => monaco.Uri.parse(`file:///${ROOT}/${root}/${path}`);

function modelFor(root: string, path: string, value: string) {
  const uri = uriOf(root, path);
  const m = monaco.editor.getModel(uri);
  if (m) {
    if (m.getValue() !== value) m.setValue(value);
    return m;
  }
  return monaco.editor.createModel(value, languageOf(path), uri);
}

const SEVERITY: Record<string, monaco.MarkerSeverity> = {
  error: monaco.MarkerSeverity.Error,
  warning: monaco.MarkerSeverity.Warning,
  info: monaco.MarkerSeverity.Info,
};

export default function UiCodeEditor({
  root,
  path,
  value,
  files,
  onChange,
  readOnly,
  diagnostics,
  label,
  reveal,
}: UiCodeEditorProps) {
  const host = useRef<HTMLDivElement>(null);
  const editor = useRef<monaco.editor.IStandaloneCodeEditor | null>(null);
  // ⌘S and ⌘B are the page's (they bubble out of Monaco, which binds neither)
  const change = useRef(onChange);
  change.current = onChange;

  useEffect(() => {
    const undoDefaults = applyKitDefaults();
    const undoTw = retainTailwindCompletion();
    const ed = monaco.editor.create(host.current as HTMLElement, {
      ...EDITOR_OPTIONS,
      tabSize: 2,
      ariaLabel: label,
      theme: KET_THEME,
      quickSuggestions: { strings: true, other: true, comments: false },
    });
    editor.current = ed;
    const unfollow = followKetTheme(monaco);
    const sub = ed.onDidChangeModelContent(() => change.current?.(ed.getValue()));
    return () => {
      unfollow();
      sub.dispose();
      ed.dispose();
      editor.current = null;
      undoTw();
      undoDefaults();
    };
  }, [label]);

  useEffect(
    () => () => {
      for (const m of monaco.editor.getModels())
        if (m.uri.path.startsWith(`/${ROOT}/${root}/`)) m.dispose();
    },
    [root],
  );

  // the other files as models, so imports between them resolve
  useEffect(() => {
    for (const [p, v] of Object.entries(files)) if (p !== path) modelFor(root, p, v);
    for (const m of monaco.editor.getModels()) {
      if (!m.uri.path.startsWith(`/${ROOT}/${root}/`)) continue;
      const p = m.uri.path.slice(ROOT.length + root.length + 3);
      if (p !== path && !(p in files)) m.dispose();
    }
  }, [root, path, files]);

  useEffect(() => {
    const ed = editor.current;
    if (!ed) return;
    const m = modelFor(root, path, value);
    if (ed.getModel() !== m) ed.setModel(m);
    else if (m.getValue() !== value) m.setValue(value);
  }, [root, path, value]);

  useEffect(() => editor.current?.updateOptions({ readOnly: !!readOnly }), [readOnly]);

  useEffect(() => {
    if (!reveal) return;
    editor.current?.revealLineInCenter(reveal.line);
    editor.current?.setPosition({ lineNumber: reveal.line, column: 1 });
    editor.current?.focus();
  }, [reveal]);

  // compile diagnostics as markers on their files
  useEffect(() => {
    for (const m of monaco.editor.getModels()) {
      if (!m.uri.path.startsWith(`/${ROOT}/${root}/`)) continue;
      const file = m.uri.path.slice(ROOT.length + root.length + 3);
      const markers = (diagnostics ?? [])
        .filter((d) => d.file === file)
        .map((d) => ({
          severity: SEVERITY[d.severity ?? "error"] ?? monaco.MarkerSeverity.Error,
          message: `${d.code ? `${d.code}: ` : ""}${d.message ?? ""}`,
          startLineNumber: Math.max(1, d.line ?? 1),
          startColumn: Math.max(1, d.col ?? 1),
          endLineNumber: Math.max(1, d.line ?? 1),
          endColumn: Math.max(1, d.col ?? 1) + 1,
        }));
      monaco.editor.setModelMarkers(m, "ket-ui-compile", markers);
    }
  }, [root, diagnostics]);

  return <div ref={host} className="h-full min-h-80 w-full" data-testid="ui-code-editor" />;
}
