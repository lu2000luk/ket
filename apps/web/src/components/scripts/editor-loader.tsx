// Lazy <CodeEditor>: Monaco and its workers load only where an editor mounts (08 §2.4, owner 2026-11-21).
import { lazy, Suspense } from "react";
import { Skeleton } from "@/components/ui/skeleton";
import { t } from "@/lib/i18n";
import type { Diagnostic } from "@/lib/scripts";

export interface CodeEditorProps {
  /** model namespace, e.g. `scripts/<slug>@<branch>` */
  root: string;
  path: string;
  value: string;
  onChange?: (value: string) => void;
  onSave?: () => void;
  readOnly?: boolean;
  /** `.ket/env.d.ts` of the project (script_types.generate) */
  typesOverlay?: string;
  /** `node_modules/<pkg>/…` declaration files of the pinned npm imports (script_versions.npm_types) */
  npmTypes?: Record<string, string>;
  diagnostics?: Diagnostic[];
  label: string;
  /** every file of the working copy (path → text), so imports between them resolve */
  files?: Record<string, string>;
}

export interface DiffEditorProps {
  /** the file path (its language) */
  path: string;
  original: string;
  modified: string;
  label: string;
  /** one column instead of side by side */
  inline?: boolean;
}

const Lazy = lazy(() => import("./code-editor"));
const LazyDiff = lazy(() => import("./code-editor").then((m) => ({ default: m.DiffEditor })));

const fallback = (
  <Skeleton
    className="h-full min-h-80 w-full rounded-none"
    role="status"
    aria-label={t("scripts.editor_loading")}
  />
);

/** The lazy read-only Monaco diff of one file between two versions. */
export function DiffEditor(props: DiffEditorProps) {
  return (
    <Suspense fallback={fallback}>
      <LazyDiff {...props} />
    </Suspense>
  );
}

export function CodeEditor(props: CodeEditorProps) {
  return (
    <Suspense fallback={fallback}>
      <Lazy {...props} />
    </Suspense>
  );
}
