// Loading, empty, no-access and error states every page reuses (08 §2.6, §2.8: 403 is inline, not a redirect).
import { type ErrorComponentProps, Link, useRouter } from "@tanstack/react-router";
import { ChartNoAxesColumn, CircleAlert, Copy, Inbox, Lock, SearchX } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { FixSteps } from "@/components/error-fix";
import { useFirstRunEmpty } from "@/components/page";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyContent,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError } from "@/lib/api";
import { explainError, isChunkError } from "@/lib/errors";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

/** True once `active` has lasted `ms` (DESIGN.md "States": nothing under ~200 ms, then a skeleton). */
export function useDelayed(active: boolean, ms = 200): boolean {
  const [shown, setShown] = useState(false);
  useEffect(() => {
    if (!active) {
      setShown(false);
      return;
    }
    const id = setTimeout(() => setShown(true), ms);
    return () => clearTimeout(id);
  }, [active, ms]);
  return active && shown;
}

/** Shows `children` (a skeleton) only after the delay, so fast loads never flash; it holds its place from the start. */
export function Delayed({ children, ms = 200 }: { children: ReactNode; ms?: number }) {
  return <div className={cn("contents", !useDelayed(true, ms) && "invisible")}>{children}</div>;
}

function Busy({ children, className }: { children: ReactNode; className?: string }) {
  return (
    <div className={className} role="status" aria-busy="true" aria-label={t("state.loading")}>
      {children}
    </div>
  );
}

/** A page loading: header, a KPI-sized strip and a table, the shape most pages end up with. */
export function PageSkeleton() {
  return (
    <Busy className="flex flex-col gap-6 p-4 lg:p-6">
      <div className="flex flex-col gap-2">
        <Skeleton className="h-7 w-56" />
        <Skeleton className="h-4 w-80 max-w-full" />
      </div>
      <TableSkeletonRows rows={6} cols={4} />
    </Busy>
  );
}

function TableSkeletonRows({ rows, cols }: { rows: number; cols: number }) {
  return (
    <div className="overflow-hidden rounded-xl border">
      <div className="flex h-8 items-center gap-4 border-b bg-muted px-3">
        {Array.from({ length: cols }, (_, j) => (
          // biome-ignore lint/suspicious/noArrayIndexKey: placeholder cells
          <Skeleton key={j} className={j === 0 ? "h-3 w-24" : "ms-auto h-3 w-12"} />
        ))}
      </div>
      {Array.from({ length: rows }, (_, i) => (
        <div
          // biome-ignore lint/suspicious/noArrayIndexKey: placeholder rows
          key={i}
          className="flex h-(--row-h) items-center gap-4 border-b px-3 last:border-0"
        >
          {Array.from({ length: cols }, (_, j) => (
            <Skeleton
              // biome-ignore lint/suspicious/noArrayIndexKey: placeholder cells
              key={j}
              className={j === 0 ? "h-3.5 w-[40%]" : "ms-auto h-3.5 w-14"}
            />
          ))}
        </div>
      ))}
    </div>
  );
}

/** A table loading: header plus rows at the table's own row height. */
export function TableSkeleton({ rows = 8, cols = 4 }: { rows?: number; cols?: number }) {
  return (
    <Busy>
      <TableSkeletonRows rows={rows} cols={cols} />
    </Busy>
  );
}

/** A KPI strip loading: one tile per KPI, label, value and sparkline lines. */
export function KpiStripSkeleton({ count = 4 }: { count?: number }) {
  return (
    <Busy className="grid grid-cols-[repeat(auto-fit,minmax(13rem,1fr))] gap-3">
      {Array.from({ length: count }, (_, i) => (
        // the lines of a `KpiCard`: label, value, delta, trend
        // biome-ignore lint/suspicious/noArrayIndexKey: placeholder tiles
        <div key={i} className="flex flex-col gap-1 rounded-3xl border bg-card p-4">
          <Skeleton className="my-0.5 h-3 w-20" />
          <Skeleton className="h-8 w-24" />
          <Skeleton className="my-1 h-3 w-16" />
          <Skeleton className="mt-2 h-8 w-full" />
        </div>
      ))}
    </Busy>
  );
}

/** A chart loading: the dashed grid and a pulsing trend path, not a spinner (still with reduced motion). */
export function ChartSkeleton({ height = 280 }: { height?: number }) {
  return (
    <Busy className="relative w-full">
      <div className="flex h-full flex-col justify-between" style={{ height }}>
        {[0, 1, 2, 3, 4].map((i) => (
          <div key={i} className="border-gray-400 border-t border-dashed" />
        ))}
      </div>
      <svg
        aria-hidden
        className="absolute inset-0 h-full w-full animate-pulse text-gray-500 motion-reduce:animate-none"
        viewBox="0 0 100 40"
        preserveAspectRatio="none"
      >
        <path
          d="M0 30 C 12 26, 20 28, 30 22 S 50 24, 60 16 S 80 18, 100 10"
          fill="none"
          stroke="currentColor"
          strokeWidth={2}
          vectorEffect="non-scaling-stroke"
        />
      </svg>
    </Busy>
  );
}

/** A chart in its own panel loading, for a chart that shows only when its answer has points. */
export function ChartPanelSkeleton({ height }: { height?: number }) {
  return (
    <Busy className="rounded-xl border bg-card p-4">
      <ChartSkeleton height={height} />
    </Busy>
  );
}

/** A compact list loading (top lists, activity). */
export function ListSkeleton({ rows = 5 }: { rows?: number }) {
  return (
    <Busy className="flex flex-col gap-3 py-1">
      {Array.from({ length: rows }, (_, i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: placeholder rows
        <div key={i} className="flex items-center gap-3">
          <Skeleton className="h-3.5 flex-1" />
          <Skeleton className="h-3.5 w-12" />
        </div>
      ))}
    </Busy>
  );
}

function State({
  icon,
  title,
  description,
  children,
  level = 2,
}: {
  icon: ReactNode;
  title: string;
  description?: string;
  children?: ReactNode;
  /** 1 when the state is the whole page (not found, not built), 2 when inline under a page heading. */
  level?: 1 | 2;
}) {
  return (
    <Empty>
      <EmptyHeader>
        <EmptyMedia variant="icon">{icon}</EmptyMedia>
        <EmptyTitle role="heading" aria-level={level}>
          {title}
        </EmptyTitle>
        {description && <EmptyDescription>{description}</EmptyDescription>}
      </EmptyHeader>
      {children && <EmptyContent>{children}</EmptyContent>}
    </Empty>
  );
}

/** No access: the permission that is missing and who can give it, from the 403 when there is one. */
export function NoAccess({ description, error }: { description?: string; error?: ApiError }) {
  const fix = error?.fix ? explainError(error) : null;
  return (
    <State
      icon={<Lock aria-hidden />}
      title={t("state.no_access")}
      description={description ?? (fix ? undefined : t("state.no_access_body"))}
    >
      {fix && <FixSteps explained={fix} className="items-center text-center text-sm" />}
    </State>
  );
}

export function NotFound() {
  return (
    <State
      level={1}
      icon={<SearchX aria-hidden />}
      title={t("state.not_found")}
      description={t("state.not_found_body")}
    >
      <Button variant="outline" render={<Link to="/" />}>
        {t("state.go_home")}
      </Button>
    </State>
  );
}

const EMPTY_ICON = {
  "first-run": <Inbox aria-hidden />,
  "no-results": <SearchX aria-hidden />,
  error: <CircleAlert aria-hidden />,
} as const;

/**
 * An empty area (DESIGN.md "States"): `first-run` explains the area and gives one action (a button or a snippet),
 * `no-results` says the filters matched nothing (its action clears them), `error` is a failure without data.
 */
export function EmptyState({
  variant = "first-run",
  title,
  description,
  icon,
  action,
  level,
  firstRun,
}: {
  variant?: keyof typeof EMPTY_ICON;
  title: string;
  description?: string;
  icon?: ReactNode;
  action?: ReactNode;
  level?: 1 | 2;
  /** the list's first-run state whose `action` is the page's create action: the header's `HideWhenEmpty` hides */
  firstRun?: boolean;
}) {
  useFirstRunEmpty(!!firstRun && !!action && variant === "first-run");
  return (
    <div data-slot="empty-state" data-variant={variant}>
      <State
        icon={icon ?? EMPTY_ICON[variant]}
        title={title}
        description={description}
        level={level}
      >
        {action}
      </State>
    </div>
  );
}

/**
 * What an aggregate-only analytics source (Plausible, 12 §9.5) has no data for: never an empty chart, as if there
 * were none. `what` names the part ("Filtering").
 */
export function AggregateOnly({
  what,
  title,
  description,
}: {
  /** a plural: "Users" */
  what?: string;
  /** the whole title, instead of `what` */
  title?: string;
  description?: string;
}) {
  return (
    <State
      icon={<ChartNoAxesColumn aria-hidden />}
      title={
        title ?? (what ? t("source.aggregate_only_what", { what }) : t("source.aggregate_only"))
      }
      description={description}
    />
  );
}

/** What an `aggregate_only` refusal says, by the part it names; undefined for every other error. */
function refusedTitle(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || error.details?.reason !== "aggregate_only") return undefined;
  const what = String(error.details.what ?? "");
  if (!what) return t("source.aggregate_only");
  const kinds = t(`source.kinds.${what.replace("the insight kind ", "")}` as MessageKey);
  return kinds !== undefined
    ? t("source.aggregate_only_what", { what: kinds })
    : t("source.aggregate_only_one", { what: what.charAt(0).toUpperCase() + what.slice(1) });
}

/** Inline error for a failed query: 403 → no access, else what happened, why and the fix, with a retry. */
export function QueryError({
  error,
  retry,
  crash = false,
  className = "m-6",
}: {
  error: unknown;
  retry?: () => void;
  /** a route boundary: an error of no known kind is a bug of the page */
  crash?: boolean;
  /** the page-level margin; a widget passes "" so the error sits where the widget would */
  className?: string;
}) {
  if (error instanceof ApiError && error.status === 403) return <NoAccess error={error} />;
  const refused = refusedTitle(error);
  if (refused !== undefined)
    return <AggregateOnly title={refused} description={t("source.aggregate_only_body")} />;
  const e = explainError(error, crash);
  const known = e.cause !== null && !crash;
  const chunk = isChunkError(error);
  const details =
    error instanceof ApiError
      ? JSON.stringify(
          {
            code: error.code,
            status: error.status,
            message: error.message,
            request_id: error.requestId ?? null,
          },
          null,
          2,
        )
      : [e.message, error instanceof Error ? error.stack : null].filter(Boolean).join("\n");
  return (
    <Alert variant="error" className={cn("w-auto", className)}>
      <CircleAlert aria-hidden />
      <AlertTitle className="break-words first-letter:uppercase">
        {known || chunk ? e.message : t("error.title")}
      </AlertTitle>
      <AlertDescription>
        {!known && !chunk && <p className="break-words">{e.message}</p>}
        <FixSteps explained={e} offline={error instanceof ApiError && error.unreachable}>
          {chunk || crash ? (
            <Button size="sm" variant="outline" onClick={() => window.location.reload()}>
              {t("error.reload")}
            </Button>
          ) : (
            retry && (
              <Button size="sm" variant="outline" onClick={retry}>
                {t("state.retry")}
              </Button>
            )
          )}
          <Button
            size="sm"
            variant="ghost"
            onClick={() => void navigator.clipboard?.writeText(details).catch(() => {})}
          >
            <Copy aria-hidden />
            {t("state.copy_details")}
          </Button>
        </FixSteps>
      </AlertDescription>
    </Alert>
  );
}

/** Route error boundary (`errorComponent`). */
export function RouteError({ error, reset }: ErrorComponentProps) {
  const router = useRouter();
  return (
    <QueryError
      error={error}
      crash={!(error instanceof ApiError)}
      retry={() => {
        reset();
        router.invalidate();
      }}
    />
  );
}
