// The lazy Monaco editor (08 §2.4): its chunk and workers load on first mount only.
import { lazy, Suspense } from "react";
import { Skeleton } from "@/components/ui/skeleton";
import type { CodeEditorProps } from "./monaco";

const Monaco = lazy(() => import("./monaco"));

export function CodeEditor(props: CodeEditorProps) {
  return (
    <Suspense
      fallback={
        <Skeleton style={{ height: props.grow?.min ?? props.height ?? 240 }} className="w-full" />
      }
    >
      <Monaco {...props} />
    </Suspense>
  );
}
