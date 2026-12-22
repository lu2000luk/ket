// The one way an error shows (#616): what happened, why, and how to fix it, with what to act on (a page, a command, a
// setting, the docs). Used inline in forms, inside QueryError and NoAccess, and in error toasts. A screen that can fix
// a validation error itself passes a handler for the server's `details.reason` (FIXES).
import { Link, useRouter } from "@tanstack/react-router";
import { BookOpen } from "lucide-react";
import type { ReactNode } from "react";
import { Button } from "@/components/ui/button";
import { CopyButton, CopyValue } from "@/components/ui/copy-value";
import { ApiError } from "@/lib/api";
import { docsPath, type Explained, explainError, fixPath } from "@/lib/errors";
import { type MessageKey, t } from "@/lib/i18n";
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

/** The server's text with its `code` spans. */
function Text({ children }: { children: string }) {
  return children.split("`").map((s, i) =>
    i % 2 ? (
      // biome-ignore lint/suspicious/noArrayIndexKey: parts of one fixed string
      <code key={i} className="font-mono text-foreground text-mono">
        {s}
      </code>
    ) : (
      s
    ),
  );
}

/** Why it happened and how to fix it. Spans only: it also sits inside a paragraph. */
export function FixSteps({
  explained: { cause, fix, fields },
  offline = false,
  className,
  children,
}: {
  explained: Pick<Explained, "cause" | "fix" | "fields">;
  /** Ket cannot be reached: its own docs cannot either */
  offline?: boolean;
  className?: string;
  /** the screen's own buttons, size `sm`: they share the row of the links */
  children?: ReactNode;
}) {
  const router = useRouter({ warn: false });
  const params: Record<string, string | undefined> =
    (router?.state.matches.at(-1)?.params as Record<string, string>) ?? {};
  const path = fix?.page && fixPath(fix.page.path, params);
  const to = path === router?.state.location.pathname ? null : path;
  const docs = !offline && fix?.docs;
  // the failing fields say more than the code's general cause
  const why = fields.length > 0 ? null : [cause, fix?.text].filter(Boolean).join(" ");
  if (!why && fields.length === 0 && !to && !docs && !children) return null;
  const size = children ? "sm" : "xs";
  return (
    <span className={cn("flex min-w-0 flex-col items-start gap-1.5", className)}>
      {fields.slice(0, 5).map((f) => (
        <span key={f} className="max-w-full break-words">
          {f}
        </span>
      ))}
      {why && (
        <span className="max-w-full text-pretty break-words text-muted-foreground">
          <Text>{why}</Text>
        </span>
      )}
      {fix?.command && (
        <span className="flex w-full min-w-0 items-center gap-1 rounded-md border bg-muted/50 py-0.5 ps-2 pe-0.5 text-foreground">
          <code className="min-w-0 flex-1 truncate font-mono text-mono" title={fix.command}>
            {fix.command}
          </code>
          <CopyButton text={fix.command} label={t("error.command")} />
        </span>
      )}
      {fix?.setting && (
        <CopyValue value={fix.setting} label={t("error.setting")} className="text-foreground" />
      )}
      {((to && router) || docs || children) && (
        <span className="flex flex-wrap items-center gap-1.5 text-foreground">
          {to && router && (
            <Button size={size} variant="outline" render={<Link to={to as never} />}>
              {t("error.open", { page: fix?.page?.label ?? "" })}
            </Button>
          )}
          {children}
          {docs && (
            <Button
              size={size}
              variant="ghost"
              className="first:-ms-[calc(--spacing(2)-1px)]"
              render={<a href={docsPath(docs)} target="_blank" rel="noreferrer" />}
            >
              <BookOpen aria-hidden />
              {t("shell.docs")}
            </Button>
          )}
        </span>
      )}
    </span>
  );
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
  if (error === null || error === undefined || error === "") return null;
  const e = explainError(error);
  const own = fixOf(error);
  const run = own && fixes[own.reason];
  return (
    <span
      role="alert"
      className={cn("flex min-w-0 flex-col items-start gap-1 text-meta", className)}
    >
      <span className="max-w-full break-words text-destructive-foreground">{e.message}</span>
      {run ? (
        <Button size="xs" variant="outline" onClick={() => run(own.details)}>
          {t(FIXES[own.reason])}
        </Button>
      ) : (
        <FixSteps explained={e} offline={error instanceof ApiError && error.unreachable} />
      )}
    </span>
  );
}
