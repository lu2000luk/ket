// The SQL editor's Monaco (08 §2.4): ESM from our bundle, only the base editor worker (SQL needs no language
// worker), loaded lazily by the /sql route only. The language mode follows the dialect (11 §13: ClickHouse `sql`,
// DuckDB `pgsql`, Doris `mysql`); completion comes from the dialect's words and sql.schema (views, columns, property
// sugar, cohorts, KetQL variables); a server error with a line/column becomes a marker.
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import { useEffect, useRef } from "react";
import {
  completionWords,
  type Dialect,
  monacoLanguage,
  type RawDialect,
  type SqlSchema,
} from "@/lib/sql";

const env = self as unknown as { MonacoEnvironment?: monaco.Environment };
// the script editor sets its own environment with language workers; keep it if it loaded first
env.MonacoEnvironment ??= { getWorker: () => new EditorWorker() };

export interface EditorHandle {
  insert(text: string): void;
  /** Replaces the whole text (history, saved query, new) as one undoable edit. */
  setText(text: string): void;
  focus(): void;
  /** The selected text ("" when nothing is selected). */
  selection?(): string;
}

export interface SqlEditorProps {
  value: string;
  onChange(value: string): void;
  /** Ctrl/Cmd+Enter */
  onRun(): void;
  schema?: SqlSchema;
  /** the editor's dialect and the active backend's: Monaco language mode and completion follow them */
  dialect: Dialect;
  active: RawDialect;
  error?: { line: number; column: number; message: string } | null;
  label: string;
  /** id of the element that describes the editor (its keyboard hint), set as the textarea's aria-describedby */
  describedBy?: string;
  onReady?(h: EditorHandle): void;
}

// one provider per language the editor can switch to; each answers for this editor's model only
const LANGUAGES = ["sql", "pgsql", "mysql"];

const isDark = () => document.documentElement.classList.contains("dark");

export default function SqlEditor(props: SqlEditorProps) {
  const el = useRef<HTMLDivElement>(null);
  const ed = useRef<monaco.editor.IStandaloneCodeEditor | null>(null);
  // the latest props, read by the callbacks registered once at mount
  const live = useRef(props);
  live.current = props;

  // biome-ignore lint/correctness/useExhaustiveDependencies: created once; later values arrive through `live`
  useEffect(() => {
    const editor = monaco.editor.create(el.current as HTMLElement, {
      value: props.value,
      language: monacoLanguage(props.dialect, props.active),
      automaticLayout: true,
      minimap: { enabled: false },
      scrollBeyondLastLine: false,
      fontSize: 13,
      tabSize: 2,
      wordWrap: "on",
      ariaLabel: props.label,
      theme: isDark() ? "vs-dark" : "vs",
      fixedOverflowWidgets: true,
    });
    ed.current = editor;
    // the input is a textarea, or an EditContext div where the browser supports it
    if (props.describedBy)
      editor
        .getDomNode()
        ?.querySelector("textarea, .native-edit-context")
        ?.setAttribute("aria-describedby", props.describedBy);
    const subs: monaco.IDisposable[] = [
      editor.onDidChangeModelContent(() => {
        const model = editor.getModel();
        // an error marker points at text that is now edited; the next run sets a fresh one
        if (model) monaco.editor.setModelMarkers(model, "ket", []);
        live.current.onChange(editor.getValue());
      }),
      ...LANGUAGES.map((lang) =>
        monaco.languages.registerCompletionItemProvider(lang, {
          triggerCharacters: [".", "{", "'"],
          provideCompletionItems: (model, pos) => {
            if (model !== editor.getModel()) return { suggestions: [] };
            const word = model.getWordUntilPosition(pos);
            const range = new monaco.Range(
              pos.lineNumber,
              word.startColumn,
              pos.lineNumber,
              word.endColumn,
            );
            const { schema, dialect, active } = live.current;
            return { suggestions: suggestions(schema, dialect, active, range) };
          },
        }),
      ),
    ];
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Enter, () => live.current.onRun());
    const themeObserver = new MutationObserver(() =>
      monaco.editor.setTheme(isDark() ? "vs-dark" : "vs"),
    );
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["class"],
    });
    props.onReady?.({
      insert(text) {
        const sel = editor.getSelection();
        if (sel) editor.executeEdits("schema", [{ range: sel, text, forceMoveMarkers: true }]);
        editor.focus();
      },
      selection() {
        const sel = editor.getSelection();
        const model = editor.getModel();
        return sel && model ? model.getValueInRange(sel) : "";
      },
      setText(text) {
        const model = editor.getModel();
        if (!model || model.getValue() === text) return;
        editor.pushUndoStop();
        editor.executeEdits("outside", [{ range: model.getFullModelRange(), text }]);
        editor.pushUndoStop();
      },
      focus: () => editor.focus(),
    });
    return () => {
      themeObserver.disconnect();
      for (const s of subs) s.dispose();
      editor.dispose();
      ed.current = null;
    };
  }, []);

  // the dialect toggle switches the language mode in place (keeps text, undo stack and cursor)
  useEffect(() => {
    const model = ed.current?.getModel();
    if (model) monaco.editor.setModelLanguage(model, monacoLanguage(props.dialect, props.active));
  }, [props.dialect, props.active]);

  // `value` only seeds the editor: syncing every prop change would let a stale render echo eat a keystroke, so
  // outside edits go through `EditorHandle.setText`
  useEffect(() => {
    const model = ed.current?.getModel();
    if (!model) return;
    const e = props.error;
    monaco.editor.setModelMarkers(
      model,
      "ket",
      e
        ? [
            {
              severity: monaco.MarkerSeverity.Error,
              message: e.message,
              startLineNumber: e.line,
              startColumn: e.column,
              endLineNumber: e.line,
              endColumn: model.getLineMaxColumn(Math.min(e.line, model.getLineCount())),
            },
          ]
        : [],
    );
  }, [props.error]);

  return <div ref={el} className="h-full min-h-48 w-full" data-testid="sql-monaco" />;
}

function suggestions(
  schema: SqlSchema | undefined,
  dialect: Dialect,
  active: RawDialect,
  range: monaco.IRange,
): monaco.languages.CompletionItem[] {
  const K = monaco.languages.CompletionItemKind;
  const words = completionWords(dialect, active);
  const out: monaco.languages.CompletionItem[] = [
    ...words.keywords.map((k) => ({ label: k, kind: K.Keyword, insertText: k, range })),
    ...words.functions.map((f) => ({ label: f, kind: K.Function, insertText: `${f}(`, range })),
    ...words.variables.map((v) => ({
      label: `{${v}}`,
      kind: K.Variable,
      insertText: `{${v}}`,
      detail: "variable",
      range,
    })),
  ];
  for (const v of schema?.views ?? []) {
    out.push({ label: v.name, kind: K.Struct, insertText: v.name, detail: "view", range });
    for (const c of v.columns)
      out.push({
        label: c.name,
        kind: K.Field,
        insertText: c.name,
        detail: `${v.name}: ${c.type}`,
        range,
      });
  }
  // property sugar and inCohort are KetQL; raw SQL gets the views and columns only
  if (dialect !== "ketql") return out;
  for (const p of schema?.properties ?? []) {
    const label = `${p.scope === "user" ? "user.properties" : "properties"}.${p.key}`;
    out.push({ label, kind: K.Property, insertText: label, detail: p.type, range });
  }
  for (const c of schema?.cohorts ?? [])
    out.push({
      label: `inCohort('${c.id}')`,
      kind: K.Reference,
      insertText: `inCohort('${c.id}')`,
      detail: c.name,
      range,
    });
  return out;
}
