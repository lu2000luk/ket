// Who may see and write annotations here, and what a chart's annotations default to (22 §22). `<AnnotationsProvider>`
// sits in the env layout, `<AnnotationScope>` around a dashboard, a tile or an insight page. A chart outside of them
// (a public share, a test) has no annotations at all.
import { useSearch } from "@tanstack/react-router";
import {
  createContext,
  lazy,
  type ReactNode,
  Suspense,
  useCallback,
  useContext,
  useMemo,
  useState,
} from "react";
import { type Annotation, parseShown, type Shown } from "@/lib/annotations";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";

// the form stays out of the shell's chunk until someone writes
const AnnotationDialog = lazy(() => import("./dialog"));

/** What a new annotation starts from. */
export interface AnnotationDraft {
  starts_at?: string;
  ends_at?: string | null;
  dashboardId?: string;
  insightId?: string;
}

export interface AnnotationsHere {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  canWrite: boolean;
  canAdmin: boolean;
  /** the `?annotations=` toggle */
  shown: Shown;
  dashboardId?: string;
  insightId?: string;
  /** opens the form in a dialog: empty, from a draft, or on an annotation to edit */
  write: (of?: AnnotationDraft | Annotation) => void;
}

const Here = createContext<AnnotationsHere | null>(null);

/** Null where annotations do not apply. */
export const useAnnotationsHere = () => useContext(Here);

export function AnnotationsProvider({
  org,
  project,
  env,
  children,
}: {
  org: MeOrg;
  project: MeProject;
  env: MeEnv;
  children: ReactNode;
}) {
  const param = useSearch({
    strict: false,
    select: (s) => (s as { annotations?: unknown }).annotations,
  });
  const [open, setOpen] = useState(false);
  const [writing, setWriting] = useState<{ n: number; of: AnnotationDraft | Annotation } | null>(
    null,
  );
  const write = useCallback((of: AnnotationDraft | Annotation = {}) => {
    setWriting((w) => ({ n: (w?.n ?? 0) + 1, of }));
    setOpen(true);
  }, []);
  const here = useMemo<AnnotationsHere | null>(
    () =>
      can(project, "insights:read")
        ? {
            org,
            project,
            env,
            canWrite: can(project, "insights:write"),
            canAdmin: can(project, "insights:admin"),
            shown: parseShown(param),
            write,
          }
        : null,
    [org, project, env, param, write],
  );
  return (
    <Here.Provider value={here}>
      {children}
      {here && writing && (
        <Suspense fallback={null}>
          <AnnotationDialog
            key={writing.n}
            here={here}
            of={writing.of}
            open={open}
            onOpenChange={setOpen}
          />
        </Suspense>
      )}
    </Here.Provider>
  );
}

/** The charts inside belong to a dashboard or show a saved insight: its annotations show, new ones default to it. */
export function AnnotationScope({
  dashboardId,
  insightId,
  children,
}: {
  dashboardId?: string;
  insightId?: string;
  children: ReactNode;
}) {
  const up = useContext(Here);
  const here = useMemo<AnnotationsHere | null>(() => {
    if (!up) return null;
    const ids = {
      dashboardId: dashboardId ?? up.dashboardId,
      insightId: insightId ?? up.insightId,
    };
    return {
      ...up,
      ...ids,
      write: (of = {}) => up.write("id" in of ? of : { ...ids, ...of }),
    };
  }, [up, dashboardId, insightId]);
  return <Here.Provider value={here}>{children}</Here.Provider>;
}
