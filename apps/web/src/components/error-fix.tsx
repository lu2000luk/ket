// Validation errors with an obvious fix, through one mechanism: the server tags the error with `details.reason`,
// FIXES names the fix for that reason, and the screen passes the handler (it knows how to fix it there). Without a
// handler, or for an untagged error, the message shows alone.
import { Button } from "@/components/ui/button";
import { ApiError } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { cn } from "@/lib/utils";

const FIXES = {
  // experiments.create / update / start: the experiment's rule does not split, or the flag has no such rule
  rule_not_split: "fix.split_rule",
  rule_missing: "fix.split_rule",
} satisfies Record<string, MessageKey>;

export type FixReason = keyof typeof FIXES;
export type FixDetails = Record<string, unknown>;
export type FixHandlers = Partial<Record<FixReason, (details: FixDetails) => void>>;

/** The fix reason of an error and its details, or null. */
export function fixOf(err: unknown): { reason: FixReason; details: FixDetails } | null {
  if (!(err instanceof ApiError)) return null;
  const reason = err.details?.reason;
  return typeof reason === "string" && reason in FIXES
    ? { reason: reason as FixReason, details: err.details }
    : null;
}

export function ErrorFix({
  error,
  fixes = {},
  className,
}: {
  error: unknown;
  fixes?: FixHandlers;
  className?: string;
}) {
  const fix = fixOf(error);
  const run = fix && fixes[fix.reason];
  return (
    <span
      role="alert"
      className={cn(
        "flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-destructive-foreground text-meta",
        className,
      )}
    >
      <span className="min-w-0">{errorMessage(error)}</span>
      {fix && run && (
        <Button size="xs" variant="outline" onClick={() => run(fix.details)}>
          {t(FIXES[fix.reason])}
        </Button>
      )}
    </span>
  );
}
