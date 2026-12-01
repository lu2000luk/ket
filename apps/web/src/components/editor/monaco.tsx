// Monaco as 08 §2.4 loads it (ESM from our bundle, workers via Vite ?worker, no CDN), for JSON payloads and the
// expanded KEX editor. Only reached through the lazy `CodeEditor` in ./index.tsx, so it never joins a route chunk.
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import { useEffect, useRef } from "react";
import { EDITOR_OPTIONS, followKetTheme, KET_THEME } from "./theme";

const env = self as unknown as { MonacoEnvironment?: monaco.Environment };
// the script editor may already have set a richer environment (ts.worker)
env.MonacoEnvironment ??= {
  getWorker: (_id, label) => (label === "json" ? new JsonWorker() : new EditorWorker()),
};

// KEX (05 §3.2): CEL-syntax subset; tokens only.
// shortcut: no completions from the schema endpoint yet; add them with the SQL editor's schema completion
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
}

export interface CodeEditorProps {
  value: string;
  onChange: (value: string) => void;
  language: "json" | "kex";
  label: string;
  height?: number;
  /** the height follows the content between these two (px) instead of a fixed `height` */
  grow?: { min: number; max: number };
  /** no border or radius: the caller frames the editor (a header above it) */
  bare?: boolean;
}

export default function MonacoEditor({
  value,
  onChange,
  language,
  label,
  height = 240,
  grow,
  bare,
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
    return () => {
      unfollow();
      sub.dispose();
      sized.dispose();
      e.dispose();
      editor.current = null;
    };
  }, [language, label]);

  useEffect(() => {
    const e = editor.current;
    if (e && e.getValue() !== value) e.setValue(value);
  }, [value]);

  return (
    <div
      ref={host}
      style={{ height: grow ? grow.min : height }}
      className={bare ? "overflow-hidden" : "overflow-hidden rounded-lg border"}
    />
  );
}
