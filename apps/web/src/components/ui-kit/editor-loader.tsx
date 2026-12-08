// Lazy <UiCodeEditor>: Monaco loads only when an item editor mounts.
import { lazy, Suspense } from "react";
import { Skeleton } from "@/components/ui/skeleton";
import { t } from "@/lib/i18n";
import type { Diag } from "./parts";

export interface UiCodeEditorProps {
  /** model namespace: the item path at its branch */
  root: string;
  path: string;
  value: string;
  /** every text file of the working set, so imports resolve */
  files: Record<string, string>;
  onChange?: (value: string) => void;
  readOnly?: boolean;
  diagnostics?: Diag[];
  label: string;
  /** jump to a line (a new object each time) */
  reveal?: { line: number } | null;
}

const Lazy = lazy(() => import("./code-editor"));

export function UiCodeEditor(props: UiCodeEditorProps) {
  return (
    <Suspense
      fallback={
        <Skeleton
          className="h-full min-h-80 w-full rounded-none"
          role="status"
          aria-label={t("scripts.editor_loading")}
        />
      }
    >
      <Lazy {...props} />
    </Suspense>
  );
}
