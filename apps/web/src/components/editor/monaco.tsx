// Monaco as 08 §2.4 loads it (ESM from our bundle, workers via Vite ?worker, no CDN), for JSON payloads, the
// expanded KEX editor and message templates (Liquid). Only reached through the lazy `CodeEditor` in ./index.tsx, so it never joins a route chunk.
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import {
  conf as tsConf,
  language as tsLanguage,
} from "monaco-editor/languages/definitions/typescript/typescript.js";
import { type RefObject, useEffect, useRef } from "react";
import { EDITOR_OPTIONS, followKetTheme, KET_THEME } from "./theme";

const env = self as unknown as { MonacoEnvironment?: monaco.Environment };
// the script editor may already have set a richer environment (ts.worker)
env.MonacoEnvironment ??= {
  getWorker: (_id, label) => (label === "json" ? new JsonWorker() : new EditorWorker()),
};

// KEX (05 §3.2): CEL-syntax subset. Completions come per editor (`completions`, e.g. the request trace variables, or a
// template's variable namespace), looked up by model in one provider registered with each language.
const KEX_COMPLETIONS = new Map<string, KexCompletion[]>();
const completionProvider: monaco.languages.CompletionItemProvider = {
  triggerCharacters: ["."],
  provideCompletionItems: (model, pos) => {
    const list = KEX_COMPLETIONS.get(model.uri.toString()) ?? [];
    // the dotted name before the cursor (`request.ty`) is replaced as a whole
    const before = model.getLineContent(pos.lineNumber).slice(0, pos.column - 1);
    const typed = /[A-Za-z_][\w.]*$/.exec(before)?.[0] ?? "";
    const range = new monaco.Range(
      pos.lineNumber,
      pos.column - typed.length,
      pos.lineNumber,
      pos.column,
    );
    return {
      suggestions: list.map((c) => ({
        label: c.label,
        kind: monaco.languages.CompletionItemKind.Variable,
        insertText: c.insert ?? c.label,
        detail: c.detail,
        documentation: c.documentation,
        range,
      })),
    };
  },
};

if (!monaco.languages.getLanguages().some((l) => l.id === "kex")) {
  monaco.languages.register({ id: "kex" });
  monaco.languages.setMonarchTokensProvider("kex", {
    keywords: ["in", "true", "false", "null", "has"],
    tokenizer: {
      root: [
        [/[A-Za-z_]\w*/, { cases: { "@keywords": "keyword", "@default": "identifier" } }],
        [/\d+(\.\d+)?([eE][+-]?\d+)?/, "number"],
        [/"([^"\\]|\\.)*"/, "string"],
        [/'([^'\\]|\\.)*'/, "string"],
        [/&&|\|\||[=!<>]=?|[+\-*/%?:]/, "operator"],
      ],
    },
  });
  monaco.languages.registerCompletionItemProvider("kex", completionProvider);
  // message templates (05 §11.5): Monaco's own Liquid tokenizer (HTML or MJML around the tags) plus the namespace
  monaco.languages.registerCompletionItemProvider("liquid", completionProvider);
  // React email templates (19 §10): TypeScript highlighting without the TS worker; the server compile gives the
  // diagnostics (markers), so this editor needs no language service
  monaco.languages.register({ id: "ket-tsx" });
  monaco.languages.setMonarchTokensProvider("ket-tsx", tsLanguage);
  monaco.languages.setLanguageConfiguration("ket-tsx", tsConf);
}

export interface KexCompletion {
  label: string;
  detail?: string;
  documentation?: string;
  /** what goes into the text, when that is not the label */
  insert?: string;
}

/** A compile error at a 1-based line and column. */
export interface EditorMarker {
  line: number;
  col: number;
  message: string;
}

export interface CodeEditorProps {
  value: string;
  onChange: (value: string) => void;
  language: "json" | "kex" | "liquid" | "plaintext" | "ket-tsx";
  label: string;
  height?: number;
  /** the height follows the content between these two (px) instead of a fixed `height` */
  grow?: { min: number; max: number };
  /** no border or radius: the caller frames the editor (a header above it) */
  bare?: boolean;
  /** shown, never edited (a repo template's files) */
  readOnly?: boolean;
  /** kex, liquid: names offered by autocomplete */
  completions?: KexCompletion[];
  /** errors underlined in the text */
  markers?: EditorMarker[];
  /** gets the way to put a text at the caret, for a menu beside the editor */
  insertRef?: RefObject<((text: string) => void) | null>;
}

export default function MonacoEditor({
  value,
  onChange,
  language,
  label,
  height = 240,
  grow,
  bare,
  completions,
  markers,
  readOnly,
  insertRef,
}: CodeEditorProps) {
  const host = useRef<HTMLDivElement>(null);
  const editor = useRef<monaco.editor.IStandaloneCodeEditor | null>(null);
  const changed = useRef(onChange);
  changed.current = onChange;

  // biome-ignore lint/correctness/useExhaustiveDependencies: created once per language; `value` syncs below
  useEffect(() => {
    if (!host.current) return;
    const e = monaco.editor.create(host.current, {
      value,
      language,
      ...EDITOR_OPTIONS,
      ariaLabel: label,
      theme: KET_THEME,
      // a KEX condition sits mid-form: Tab moves focus on instead of indenting (Ctrl+M toggles it)
      tabFocusMode: language === "kex",
      readOnly,
      wordWrap: language === "liquid" || language === "plaintext" ? "on" : undefined,
    });
    // the token theme follows the theme toggle (it flips the `dark` class on <html>)
    const unfollow = followKetTheme(monaco);
    const sub = e.onDidChangeModelContent(() => changed.current(e.getValue()));
    const fitHeight = () => {
      if (!grow || !host.current) return;
      const h = Math.min(grow.max, Math.max(grow.min, e.getContentHeight()));
      host.current.style.height = `${h}px`;
    };
    const sized = e.onDidContentSizeChange(fitHeight);
    fitHeight();
    editor.current = e;
    if (insertRef)
      insertRef.current = (text) => {
        const at = e.getSelection();
        if (!at) return;
        e.pushUndoStop();
        e.executeEdits("insert", [{ range: at, text, forceMoveMarkers: true }]);
        e.pushUndoStop();
        e.focus();
      };
    return () => {
      if (insertRef) insertRef.current = null;
      unfollow();
      sub.dispose();
      sized.dispose();
      e.dispose();
      editor.current = null;
    };
  }, [language, label]);

  useEffect(() => editor.current?.updateOptions({ readOnly }), [readOnly]);

  useEffect(() => {
    const e = editor.current;
    if (e && e.getValue() !== value) e.setValue(value);
  }, [value]);

  // biome-ignore lint/correctness/useExhaustiveDependencies: re-keyed when the editor is recreated
  useEffect(() => {
    const uri = editor.current?.getModel()?.uri.toString();
    if (!uri || !completions) return;
    KEX_COMPLETIONS.set(uri, completions);
    return () => void KEX_COMPLETIONS.delete(uri);
  }, [completions, language, label]);

  // biome-ignore lint/correctness/useExhaustiveDependencies: re-keyed when the editor is recreated
  useEffect(() => {
    const model = editor.current?.getModel();
    if (!model) return;
    monaco.editor.setModelMarkers(
      model,
      "ket",
      (markers ?? []).map((m) => {
        const line = Math.min(Math.max(1, m.line), model.getLineCount());
        const col = Math.max(1, m.col);
        return {
          severity: monaco.MarkerSeverity.Error,
          message: m.message,
          startLineNumber: line,
          startColumn: col,
          endLineNumber: line,
          endColumn: Math.max(
            col + 1,
            model.getWordAtPosition({ lineNumber: line, column: col })?.endColumn ?? col + 1,
          ),
        };
      }),
    );
  }, [markers, language, label]);

  return (
    <div
      ref={host}
      style={{ height: grow ? grow.min : height }}
      className={bare ? "overflow-hidden" : "overflow-hidden rounded-lg border"}
    />
  );
}
