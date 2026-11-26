// <CodeEditor> (08 §2.1, §2.4): Monaco as ESM from our own bundle, workers via Vite ?worker (no CDN, CSP-clean).
// This module is the lazy chunk: only the editor routes import it (through ./editor-loader).
import ketTypes from "@ket/script-types/index.d.ts?raw";
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import TsWorker from "monaco-editor/language/typescript/ts.worker?worker";
import { useEffect, useRef } from "react";
import { EDITOR_OPTIONS, followKetTheme, KET_THEME } from "@/components/editor/theme";
import { type Diagnostic, languageOf } from "@/lib/scripts";
import type { CodeEditorProps, DiffEditorProps } from "./editor-loader";

(self as unknown as { MonacoEnvironment: monaco.Environment }).MonacoEnvironment = {
  getWorker: (_id, label) =>
    label === "typescript" || label === "javascript"
      ? new TsWorker()
      : label === "json"
        ? new JsonWorker()
        : new EditorWorker(),
};

// compiler options mirror the server build (esbuild target, es2023, no DOM, strict)
const ts = monaco.typescript;
for (const d of [ts.typescriptDefaults, ts.javascriptDefaults]) {
  d.setCompilerOptions({
    target: ts.ScriptTarget.ES2020,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.NodeJs,
    lib: ["es2023"],
    strict: true,
    allowJs: true,
    noEmit: true,
    allowNonTsExtensions: true,
  });
}
ts.typescriptDefaults.addExtraLib(ketTypes, "file:///node_modules/@ket/script-types/index.d.ts");
ts.javascriptDefaults.addExtraLib(ketTypes, "file:///node_modules/@ket/script-types/index.d.ts");
// URL and npm: imports type as `any` (no TS2307 squiggles on code that builds); bare npm imports get the `.d.ts` of
// the pinned versions from script_versions.npm_types (setNpmTypes)
const REMOTE_MODULES =
  'declare module "https://*";\ndeclare module "http://*";\ndeclare module "npm:*";\n';
ts.typescriptDefaults.addExtraLib(REMOTE_MODULES, "file:///node_modules/@ket/remote-modules.d.ts");
ts.javascriptDefaults.addExtraLib(REMOTE_MODULES, "file:///node_modules/@ket/remote-modules.d.ts");

// the runtime has console.* (workerd; a scratch run streams it), and a scratch source is a function body, so a
// top-level `return` (TS1108) and `await` (TS1375, TS1378: the body is async) are fine there; a script that does it gets the server build's diagnostic instead
const RUNTIME_GLOBALS = `declare var console: {
  log(...a: unknown[]): void; info(...a: unknown[]): void; warn(...a: unknown[]): void;
  error(...a: unknown[]): void; debug(...a: unknown[]): void;
};
`;
for (const d of [ts.typescriptDefaults, ts.javascriptDefaults]) {
  d.addExtraLib(RUNTIME_GLOBALS, "file:///node_modules/@ket/runtime-globals.d.ts");
  d.setDiagnosticsOptions({
    ...d.getDiagnosticsOptions(),
    diagnosticCodesToIgnore: [1108, 1375, 1378],
  });
}

let overlay: monaco.IDisposable[] = [];
/** The project overlay (`.ket/env.d.ts` from script_types.generate): typed config keys, models, connectors. */
function setOverlay(text: string | undefined) {
  for (const d of overlay) d.dispose();
  overlay = text
    ? [
        ts.typescriptDefaults.addExtraLib(text, "file:///.ket/env.d.ts"),
        ts.javascriptDefaults.addExtraLib(text, "file:///.ket/env.d.ts"),
      ]
    : [];
}

let npm: monaco.IDisposable[] = [];
/** The declaration files of the script's pinned npm imports, under `file:///node_modules/` (08 §2.4). */
function setNpmTypes(files: Record<string, string> | undefined) {
  for (const d of npm) d.dispose();
  npm = Object.entries(files ?? {}).flatMap(([p, text]) => [
    ts.typescriptDefaults.addExtraLib(text, `file:///${p}`),
    ts.javascriptDefaults.addExtraLib(text, `file:///${p}`),
  ]);
}

const uriOf = (root: string, path: string) => monaco.Uri.parse(`file:///${root}/${path}`);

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

export default function CodeEditor({
  root,
  path,
  value,
  onChange,
  readOnly,
  typesOverlay,
  npmTypes,
  diagnostics,
  label,
  onSave,
  files,
}: CodeEditorProps) {
  const host = useRef<HTMLDivElement>(null);
  const editor = useRef<monaco.editor.IStandaloneCodeEditor | null>(null);
  const change = useRef(onChange);
  const save = useRef(onSave);
  change.current = onChange;
  save.current = onSave;

  useEffect(() => {
    const ed = monaco.editor.create(host.current as HTMLElement, {
      ...EDITOR_OPTIONS,
      tabSize: 2,
      ariaLabel: label,
      theme: KET_THEME,
    });
    editor.current = ed;
    // the token theme follows the app theme (account appearance, OS change) without a remount
    const unfollow = followKetTheme(monaco);
    const sub = ed.onDidChangeModelContent(() => change.current?.(ed.getValue()));
    ed.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS, () => save.current?.());
    return () => {
      unfollow();
      sub.dispose();
      ed.dispose();
      editor.current = null;
    };
  }, [label]);

  useEffect(() => setOverlay(typesOverlay), [typesOverlay]);
  useEffect(() => setNpmTypes(npmTypes), [npmTypes]);

  // models of a root (script dir @ branch) go when the editor leaves it, so a long session does not pile them up
  useEffect(
    () => () => {
      for (const m of monaco.editor.getModels())
        if (m.uri.path.startsWith(`/${root}/`)) m.dispose();
    },
    [root],
  );

  // (declared before the open file's effect so its first type check sees them) the other files of the working copy as models too, so relative imports between them resolve and type-check;
  // a file gone from the working copy loses its model
  useEffect(() => {
    if (!files) return;
    for (const [p, v] of Object.entries(files)) if (p !== path) modelFor(root, p, v);
    for (const m of monaco.editor.getModels()) {
      if (!m.uri.path.startsWith(`/${root}/`)) continue;
      const p = m.uri.path.slice(root.length + 2);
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

  // server diagnostics (bundle errors, forbidden imports) as markers on their files
  useEffect(() => {
    for (const m of monaco.editor.getModels()) {
      if (!m.uri.path.startsWith(`/${root}/`)) continue;
      const file = m.uri.path.slice(root.length + 2);
      const markers = (diagnostics ?? [])
        .filter((d: Diagnostic) => (d.file ?? "index.ts") === file)
        .map((d: Diagnostic) => ({
          severity: SEVERITY[d.severity ?? "error"] ?? monaco.MarkerSeverity.Error,
          message: `${d.source ?? "build"}: ${d.message ?? ""}`,
          // Monaco positions start at 1; a server 0 would drop the marker
          startLineNumber: Math.max(1, d.line ?? 1),
          startColumn: Math.max(1, d.column ?? 1),
          endLineNumber: Math.max(1, d.line ?? 1),
          endColumn: Math.max(1, d.column ?? 1) + 1,
        }));
      monaco.editor.setModelMarkers(m, "ket-build", markers);
    }
  }, [root, diagnostics]);

  return <div ref={host} className="h-full min-h-80 w-full" data-testid="code-editor" />;
}

/**
 * Side-by-side diff of two versions of one file (read-only), `script_versions.files` on both sides. Models live
 * under `diff/` so they never collide with the editor's working copy.
 */
export function DiffEditor({ path, original, modified, label, inline }: DiffEditorProps) {
  const host = useRef<HTMLDivElement>(null);
  const editor = useRef<monaco.editor.IStandaloneDiffEditor | null>(null);

  useEffect(() => {
    const ed = monaco.editor.createDiffEditor(host.current as HTMLElement, {
      ...EDITOR_OPTIONS,
      readOnly: true,
      originalEditable: false,
      renderSideBySide: !inline,
      useInlineViewWhenSpaceIsLimited: true,
      renderSideBySideInlineBreakpoint: 560,
      renderOverviewRuler: false,
      // long lines wrap instead of clipping in the narrow side-by-side panes
      wordWrap: "on",
      ariaLabel: label,
      theme: KET_THEME,
    });
    editor.current = ed;
    const unfollow = followKetTheme(monaco);
    return () => {
      unfollow();
      const m = ed.getModel();
      ed.dispose();
      m?.original.dispose();
      m?.modified.dispose();
      editor.current = null;
    };
  }, [label, inline]);

  useEffect(() => {
    const ed = editor.current;
    if (!ed) return;
    const lang = languageOf(path);
    const old = ed.getModel();
    ed.setModel({
      original: monaco.editor.createModel(original, lang),
      modified: monaco.editor.createModel(modified, lang),
    });
    old?.original.dispose();
    old?.modified.dispose();
  }, [path, original, modified]);

  return <div ref={host} className="h-full min-h-80 w-full" data-testid="diff-editor" />;
}
