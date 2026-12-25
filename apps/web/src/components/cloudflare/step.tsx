// The frame of one step of the Cloudflare dialog (#588): a panel of steady height, Back on the left, the step's own
// buttons on the right; and the list of things a step does one after another, each with its own result and retry.
import { ArrowLeft, Check, CircleAlert } from "lucide-react";
import { type ReactNode, useCallback, useEffect, useRef, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Button } from "@/components/ui/button";
import { DialogFooter, DialogPanel } from "@/components/ui/dialog";
import { Spinner } from "@/components/ui/spinner";
import { t } from "@/lib/i18n";
import { cn, popIn } from "@/lib/utils";

export interface StepProps {
  envId: string;
  onNext: () => void;
  onBack: () => void;
}

/** One height for every step, so the title and the buttons stay where they are; longer ones scroll. */
export const STEP_HEIGHT = "h-144";

export function StepFrame({
  onBack,
  backLabel,
  busy,
  actions,
  children,
}: {
  onBack: () => void;
  /** the step is changing things: leaving now would hide how that ends */
  busy?: boolean;
  /** where the button leads, when it is not the step before */
  backLabel?: string;
  actions: ReactNode;
  children: ReactNode;
}) {
  return (
    <>
      <DialogPanel className="flex min-h-96 flex-col gap-4">{children}</DialogPanel>
      <DialogFooter>
        <Button
          type="button"
          variant="ghost"
          className="sm:me-auto"
          disabled={busy}
          onClick={onBack}
        >
          {!backLabel && <ArrowLeft aria-hidden className="rtl:rotate-180" />}
          {backLabel ?? t("cf.back")}
        </Button>
        {actions}
      </DialogFooter>
    </>
  );
}

export type Run = { state: "running" | "done" } | { state: "failed"; error: unknown };

/**
 * Runs `fn` for each key in turn: a failure is kept on its row and the rest go on; `run` with the same key retries.
 * `onAllDone` follows once every one of `wanted` (the step's picks now) is done, unless the step was left before.
 */
export function useRuns(wanted: readonly string[], onAllDone: () => void) {
  const [runs, setRuns] = useState<Record<string, Run>>({});
  const done = useRef(new Set<string>());
  const left = useRef(false);
  const latest = useRef({ wanted, onAllDone });
  useEffect(() => {
    latest.current = { wanted, onAllDone };
  });
  useEffect(() => {
    left.current = false;
    return () => {
      left.current = true;
    };
  }, []);
  const run = useCallback(
    async (keys: readonly string[], fn: (key: string) => Promise<unknown>) => {
      for (const key of keys) {
        setRuns((r) => ({ ...r, [key]: { state: "running" } }));
        try {
          await fn(key);
          done.current.add(key);
          setRuns((r) => ({ ...r, [key]: { state: "done" } }));
        } catch (error) {
          setRuns((r) => ({ ...r, [key]: { state: "failed", error } }));
        }
      }
      if (left.current || !latest.current.wanted.every((k) => done.current.has(k))) return;
      left.current = true;
      latest.current.onAllDone();
    },
    [],
  );
  return { runs, run, busy: Object.values(runs).some((r) => r.state === "running") };
}

export function RunState({ run }: { run: Run | undefined }) {
  return (
    <span role="status" className="flex size-4 shrink-0 items-center justify-center">
      {run?.state === "running" ? (
        <Spinner className="size-4" aria-label={t("cf.working")} />
      ) : run?.state === "done" ? (
        <Check aria-label={t("cf.done")} className={cn("size-4 text-success-foreground", popIn)} />
      ) : run?.state === "failed" ? (
        <CircleAlert aria-label={t("cf.failed")} className="size-4 text-destructive-foreground" />
      ) : null}
    </span>
  );
}

export function RunError({ run, onRetry }: { run: Run | undefined; onRetry: () => void }) {
  if (run?.state !== "failed") return null;
  return (
    <div className="flex flex-col items-start gap-2 pb-2">
      <ErrorFix error={run.error} />
      <Button type="button" size="xs" variant="outline" onClick={onRetry}>
        {t("state.retry")}
      </Button>
    </div>
  );
}
