// S-UI2: Monaco as 08 §2.4 loads it: ESM from our own bundle, workers via Vite ?worker (no CDN, no blob).
import * as monaco from "monaco-editor";
import EditorWorker from "monaco-editor/editor/editor.worker?worker";
import JsonWorker from "monaco-editor/language/json/json.worker?worker";
import TsWorker from "monaco-editor/language/typescript/ts.worker?worker";
import { useEffect, useRef } from "react";

(self as unknown as { MonacoEnvironment: monaco.Environment }).MonacoEnvironment = {
  getWorker: (_id, label) =>
    label === "typescript" || label === "javascript"
      ? new TsWorker()
      : label === "json"
        ? new JsonWorker()
        : new EditorWorker(),
};

export default function Editor() {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const ed = monaco.editor.create(ref.current as HTMLElement, {
      value: "export default function hook(ctx: { n: number }) {\n  return ctx.n + 1;\n}\n",
      language: "typescript",
      automaticLayout: true,
    });
    return () => ed.dispose();
  }, []);
  return <div ref={ref} data-testid="editor" style={{ height: 300 }} />;
}
