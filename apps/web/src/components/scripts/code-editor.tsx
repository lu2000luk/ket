// <CodeEditor> (08 §2.1, §2.4): Monaco as ESM from our own bundle, workers via Vite ?worker (no CDN, CSP-clean).
// This module is the lazy chunk: only the editor routes import it (through ./editor-loader).
import ketTypes from "@ket/script-types/index.d.ts?raw";
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import TsWorker from "monaco-editor/language/typescript/ts.worker?worker";
import { useEffect, useRef } from "react";
import { type Diagnostic, languageOf } from "@/lib/scripts";
import type { CodeEditorProps } from "./editor-loader";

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
// shortcut: URL and npm: imports type as `any` (no TS2307 squiggles on code that builds); serve the `.d.ts` of the
// script's pinned imports (08 §2.4) when the script-types endpoint lands
const REMOTE_MODULES =
  'declare module "https://*";\ndeclare module "http://*";\ndeclare module "npm:*";\n';
ts.typescriptDefaults.addExtraLib(REMOTE_MODULES, "file:///node_modules/@ket/remote-modules.d.ts");
ts.javascriptDefaults.addExtraLib(REMOTE_MODULES, "file:///node_modules/@ket/remote-modules.d.ts");

const isDark = () => document.documentElement.classList.contains("dark");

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
  diagnostics,
  label,
  onSave,
}: CodeEditorProps) {
  const host = useRef<HTMLDivElement>(null);
  const editor = useRef<monaco.editor.IStandaloneCodeEditor | null>(null);
  const change = useRef(onChange);
  const save = useRef(onSave);
  change.current = onChange;
  save.current = onSave;

  useEffect(() => {
    const ed = monaco.editor.create(host.current as HTMLElement, {
      automaticLayout: true,
      minimap: { enabled: false },
      fontSize: 13,
      tabSize: 2,
      scrollBeyondLastLine: false,
      ariaLabel: label,
      theme: isDark() ? "vs-dark" : "vs",
    });
    editor.current = ed;
    // follow the app theme (account appearance, OS change) without a remount
    const themeObserver = new MutationObserver(() =>
      monaco.editor.setTheme(isDark() ? "vs-dark" : "vs"),
    );
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class"],
    });
    const sub = ed.onDidChangeModelContent(() => change.current?.(ed.getValue()));
    ed.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS, () => save.current?.());
    return () => {
      themeObserver.disconnect();
      sub.dispose();
      ed.dispose();
      editor.current = null;
    };
  }, [label]);

  useEffect(() => setOverlay(typesOverlay), [typesOverlay]);

  // models of a root (script dir @ branch) go when the editor leaves it, so a long session does not pile them up
  useEffect(
    () => () => {
      for (const m of monaco.editor.getModels())
        if (m.uri.path.startsWith(`/${root}/`)) m.dispose();
    },
    [root],
  );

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
