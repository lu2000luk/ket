// The one status badge (DESIGN.md "Status"): a colored dot plus the label, so the color is never alone. Tones come
// from the semantic tokens; unknown statuses are neutral.
import type { ReactNode } from "react";
import { Tip } from "@/components/ui/tooltip";
import { cn } from "@/lib/utils";

export type Tone = "success" | "warning" | "error" | "info" | "neutral" | "brand";

const DOT: Record<Tone, string> = {
  success: "bg-success",
  warning: "bg-warning",
  error: "bg-destructive",
  info: "bg-info",
  neutral: "bg-gray-600",
  brand: "bg-brand",
};

/** Statuses used across the Ops (deployments, jobs, deliveries, exports, DSRs, checks…) and their tone. */
const TONES: Record<string, Tone> = {
  ok: "success",
  ready: "success",
  active: "success",
  applied: "success",
  closed: "success",
  succeeded: "success",
  promoted: "success",
  cached: "success",
  success: "success",
  received: "success",
  done: "success",
  complete: "success",
  completed: "success",
  delivered: "success",
  healthy: "success",
  operational: "success",
  resolved: "success",
  enabled: "success",
  live: "success",
  synced: "success",
  building: "info",
  running: "info",
  canary: "info",
  queued: "info",
  scheduled: "info",
  in_progress: "info",
  validating: "info",
  finalizing: "info",
  cancelling: "info",
  new: "info",
  pending: "warning",
  drifted: "warning",
  paused: "warning",
  half_open: "warning",
  rolled_back: "warning",
  missing: "warning",
  retired: "warning",
  degraded: "warning",
  retrying: "warning",
  regressed: "warning",
  escalating: "warning",
  client_aborted: "warning",
  capped: "warning",
  low_confidence: "warning",
  rejected: "error",
  upstream_error: "error",
  failed: "error",
  error: "error",
  failing: "error",
  open: "error",
  timeout: "error",
  killed: "error",
  quarantined: "error",
  mismatch: "error",
  chain_broken: "error",
  down: "error",
  unresolved: "error",
  untested: "neutral",
  superseded: "neutral",
  canceled: "neutral",
  cancelled: "neutral",
  skipped: "neutral",
  destroyed: "neutral",
  expired: "neutral",
  disabled: "neutral",
  ignored: "neutral",
  archived: "neutral",
};

export const toneOf = (status: string | null | undefined): Tone =>
  (status && TONES[status]) || "neutral";

/** A coss Badge variant name as a tone (pages that computed a variant before StatusBadge existed). */
export const toneFromVariant = (v: string | null | undefined): Tone =>
  v === "success" || v === "warning" || v === "error" || v === "info"
    ? v
    : v === "destructive"
      ? "error"
      : "neutral";

export function StatusBadge({
  status,
  tone,
  label,
  title,
  className,
  plain = false,
}: {
  status?: string | null;
  tone?: Tone;
  /** the visible text; defaults to the status with underscores as spaces */
  label?: ReactNode;
  title?: string;
  className?: string;
  /** dot + text without the badge frame: a level or priority next to the row's one status badge */
  plain?: boolean;
}) {
  if (!status && label === undefined) return <span className="text-muted-foreground">—</span>;
  const tn = tone ?? toneOf(status);
  const raw = label === undefined || label === status;
  const badge = (
    <span
      data-slot="status-badge"
      data-tone={tn}
      className={cn(
        plain
          ? "inline-flex max-w-full shrink-0 items-center gap-1.5 text-foreground"
          : "inline-flex h-5 max-w-full shrink-0 items-center gap-1.5 rounded-sm border px-1.5 font-medium text-micro text-foreground",
        className,
      )}
    >
      <span aria-hidden className={cn("size-1.5 shrink-0 rounded-full", DOT[tn])} />
      {/* a status shown as is reads in sentence case, like every passed label ("failing" → "Failing", "ok" → "OK") */}
      <span className={cn("truncate", raw && "first-letter:uppercase")}>
        {raw && status === "ok" ? "OK" : (label ?? status?.replace(/_/g, " "))}
      </span>
    </span>
  );
  return title ? <Tip label={title}>{badge}</Tip> : badge;
}
