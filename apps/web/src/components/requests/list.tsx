// The kept requests list (13 §19 `/requests`, `/admin/requests`): URL filters (type, source, status class, keep reason,
// linked record kind, errors, a minimum duration), the time range, a 5 s live mode and the id box that opens a pasted
// `req_…`, `air_…`, trace id, ray id or client request id. Behind an edge (27 §11.2, 28 §14) it also filters by the edge,
// replica, replica region and edge region, and an edge status or "Edge only" filter lists the edge's HTTP logs instead
// (`railway_edge.*`, both edges). `?edge=<ray id>` (a `cloudflare_ray` link) opens that ray.
import { Link, Navigate, useNavigate } from "@tanstack/react-router";
import { Settings2 } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { useBounds } from "@/components/ai-obs/parts";
import {
  FilterBar,
  type FilterDef,
  LiveButton,
  TimeRangePicker,
  ToggleChip,
  useUrlSearch,
} from "@/components/filter-bar";
import { NoMatch } from "@/components/otel/parts";
import { Page, PageHeader, type PageTab } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { type OpName, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  EDGE_KINDS,
  type EdgeHttpLog,
  KEEP_REASONS,
  LINK_KINDS,
  REQUEST_SOURCES,
  REQUEST_TYPES,
  type RequestTrace,
  shortRailwayId,
} from "@/lib/requests";
import { EdgeLogsGrid, edgeLabel } from "./edge";
import { IdLookup, keepLabel, kindLabel, RequestsGrid } from "./parts";

const KEYS = [
  "type",
  "source",
  "status_class",
  "keep_reason",
  "link_kind",
  "min_ms",
  "errors",
] as const;
const MIN_MS = [100, 500, 1000, 3000, 10_000];
/** the edge filters; the first two switch the list to the edge's HTTP logs */
const EDGE_KEYS = [
  "edge_status",
  "edge_only",
  "edge_kind",
  "edge_region",
  "replica_region",
  "replica_id",
] as const;
const LINKED = ["route", "model", "provider", "user_id", "key_id", "script_id", "op"] as const;
const ALL_KEYS = [...KEYS, ...EDGE_KEYS, ...LINKED];
const TRACE_ONLY_KEYS = [...KEYS, ...LINKED, "replica_region"];

type EdgePage = { logs: EdgeHttpLog[]; next: string | null };

const uniq = (xs: (string | null | undefined)[]) =>
  [...new Set(xs.filter((x): x is string => !!x))].sort();

export function RequestsListPage({
  op,
  input: scope,
  tabs,
  detailBase,
  userHref,
  footer,
}: {
  op: Extract<OpName, "request_traces.list" | "request_traces.list_instance">;
  /** the scope ids (`env_id` or `org_id`) */
  input: Record<string, unknown>;
  tabs: PageTab[];
  /** the detail pages' parent path (`…/requests`) */
  detailBase: string;
  userHref: ((userId: string) => string) | null;
  /** after the list, from its loaded rows */
  footer?: (rows: RequestTrace[]) => ReactNode;
}) {
  const navigate = useNavigate();
  const { search, set } = useUrlSearch();
  const bounds = useBounds("24h");
  const [live, setLive] = useState(false);
  // the router parses `?min_ms=3000` into a number
  const str = (k: string) =>
    search[k] === undefined || search[k] === null || search[k] === ""
      ? undefined
      : String(search[k]);

  const edgeOp = op === "request_traces.list" ? "railway_edge.list" : "railway_edge.list_instance";
  // an edge status or "Edge only" lists the edge's HTTP logs: Ket has no trace of an edge-only request
  const edgeMode = !!str("edge_status") || str("edge_only") === "1";

  // live mode leaves `to` open so each refetch reads up to the server's now
  const range: Record<string, unknown> = { ...scope, from: bounds.from, limit: 50 };
  if (!live) range.to = bounds.to;
  const input: Record<string, unknown> = { ...range };
  for (const k of ["type", "source", "keep_reason", "link_kind"]) if (str(k)) input[k] = str(k);
  if (str("status_class")) input.status_class = Number(str("status_class"));
  if (str("min_ms")) input.min_duration_ms = Number(str("min_ms"));
  if (str("errors") === "1") input.has_error = true;
  for (const k of [...LINKED, "edge_kind", "edge_region", "replica_region", "replica_id"])
    if (str(k)) input[k] = str(k);

  // the edge's HTTP logs know none of the trace filters: drop them on entering edge mode rather than hide them
  const staleTrace = edgeMode ? TRACE_ONLY_KEYS.filter((k) => str(k)) : [];
  // biome-ignore lint/correctness/useExhaustiveDependencies: per set of stale keys
  useEffect(() => {
    if (staleTrace.length) set(Object.fromEntries(staleTrace.map((k) => [k, undefined])));
  }, [staleTrace.join()]);

  const edgeInput: Record<string, unknown> = { ...range };
  if (str("edge_status")) edgeInput.status_class = Number(str("edge_status"));
  if (str("edge_only") === "1") edgeInput.edge_only = true;
  for (const k of ["edge_kind", "edge_region", "replica_id"]) if (str(k)) edgeInput[k] = str(k);

  const refresh = { staleTime: live ? 0 : 15_000, refetchInterval: live ? 5000 : (false as const) };
  const pages = useOpPages<{ requests: RequestTrace[]; next: string | null }>(op, input, {
    ...refresh,
    enabled: !edgeMode,
  });
  const edgePages = useOpPages<EdgePage>(edgeOp, edgeInput, { ...refresh, enabled: edgeMode });
  // is there an edge at all? (its logs in the range): the edge filters show only then
  const probe = useOpQuery<EdgePage>(
    edgeOp,
    { ...scope, from: bounds.from, limit: 1 },
    { retry: false, staleTime: 60_000, refetchOnWindowFocus: false },
  );
  const rows = pages.data?.pages.flatMap((p) => p.requests);
  const logs = edgePages.data?.pages.flatMap((p) => p.logs);
  const open = (id: string) =>
    void navigate({ to: `${detailBase}/${encodeURIComponent(id)}` as "/" });

  const showEdge =
    EDGE_KEYS.some((k) => str(k)) ||
    !!rows?.some((r) => r.edge_kind) ||
    (probe.data?.logs.length ?? 0) > 0;
  const seen = [...(rows ?? []), ...(logs ?? [])] as Partial<RequestTrace & EdgeHttpLog>[];
  const valued = (key: string, values: string[], label = (v: string) => v): FilterDef => ({
    key,
    label: t(`reqtrace.filter.${key}` as "reqtrace.filter.edge_region"),
    options: uniq([...values, str(key)]).map((v) => ({ value: v, label: label(v) })),
  });
  const edgeFilters: FilterDef[] = showEdge
    ? [
        {
          key: "edge_status",
          label: t("reqtrace.filter.edge_status"),
          options: [2, 3, 4, 5].map((n) => ({ value: String(n), label: `${n}xx` })),
        },
        {
          key: "edge_kind",
          label: t("reqtrace.edge.title"),
          options: EDGE_KINDS.map((v) => ({ value: v, label: edgeLabel(v) })),
        },
        valued("edge_region", uniq(seen.map((r) => r.edge_region))),
        ...(edgeMode ? [] : [valued("replica_region", uniq(seen.map((r) => r.replica_region)))]),
        valued("replica_id", uniq(seen.map((r) => r.replica_id)), shortRailwayId),
      ]
    : [];

  const traceFilters: FilterDef[] = [
    {
      key: "type",
      label: t("reqtrace.type"),
      options: REQUEST_TYPES.map((v) => ({ value: v, label: v })),
    },
    {
      key: "source",
      label: t("reqtrace.source"),
      options: REQUEST_SOURCES.map((v) => ({ value: v, label: t(`reqtrace.source.${v}`) })),
    },
    {
      key: "status_class",
      label: t("reqtrace.status"),
      options: [2, 3, 4, 5].map((n) => ({ value: String(n), label: `${n}xx` })),
    },
    {
      key: "min_ms",
      label: t("reqtrace.slower_than"),
      options: MIN_MS.map((ms) => ({
        value: String(ms),
        label: ms >= 1000 ? `${ms / 1000} s` : `${ms} ms`,
      })),
    },
    {
      key: "keep_reason",
      label: t("reqtrace.keep_reason"),
      options: KEEP_REASONS.map((v) => ({ value: v, label: keepLabel(v) })),
    },
    {
      key: "link_kind",
      label: t("reqtrace.has_link"),
      options: LINK_KINDS.map((v) => ({ value: v, label: kindLabel(v) })),
    },
    // set by links from other pages (a model, a user, a key, a script): shown as a chip so it can be cleared
    ...LINKED.filter((k) => str(k)).map((k) => ({
      key: k,
      label: t(`reqtrace.filter.${k}`),
      options: [{ value: str(k) as string, label: str(k) as string }],
    })),
  ];
  const filters = edgeMode ? edgeFilters : [...traceFilters, ...edgeFilters];
  const filtered = ALL_KEYS.some((k) => search[k] !== undefined);
  const clear = () => set(Object.fromEntries(ALL_KEYS.map((k) => [k, undefined])));
  const toolbar = (
    <FilterBar filters={filters} end={<TimeRangePicker fallback="24h" />}>
      {!edgeMode && (
        <ToggleChip
          pressed={str("errors") === "1"}
          onPressedChange={(p) => set({ errors: p ? "1" : undefined })}
        >
          {t("reqtrace.errors_only")}
        </ToggleChip>
      )}
      {showEdge && (
        <ToggleChip
          pressed={str("edge_only") === "1"}
          onPressedChange={(p) => set({ edge_only: p ? "1" : undefined })}
        >
          {t("reqtrace.edge.only")}
        </ToggleChip>
      )}
    </FilterBar>
  );
  const active = edgeMode ? edgePages : pages;
  const ray = str("edge");
  if (ray) return <Navigate to={`${detailBase}/${encodeURIComponent(ray)}` as "/"} replace />;

  return (
    <Page>
      <PageHeader
        title={t("reqtrace.title")}
        tabs={tabs}
        actions={
          <>
            <IdLookup open={open} />
            <LiveButton live={live} onChange={setLive} />
          </>
        }
      />
      {active.isError && !active.data ? (
        <QueryError error={active.error} retry={() => active.refetch()} className="" />
      ) : edgeMode ? (
        <EdgeLogsGrid
          rows={logs}
          loading={edgePages.isPending}
          paging={edgePages}
          detailBase={detailBase}
          edgeOnly={str("edge_only") === "1"}
          cloudflare={str("edge_kind") === "cloudflare"}
          toolbar={toolbar}
          empty={<NoMatch title={t("reqtrace.edge.none_match")} onClear={clear} />}
        />
      ) : (
        <RequestsGrid
          id="requests"
          rows={rows}
          loading={pages.isPending}
          paging={pages}
          hrefOf={(r) => `${detailBase}/${r.request_id}`}
          userHref={userHref}
          toolbar={toolbar}
          empty={
            filtered ? (
              <NoMatch title={t("reqtrace.none_match")} onClear={clear} />
            ) : (
              <EmptyState
                title={t("reqtrace.empty")}
                action={
                  tabs[1] && (
                    <Button variant="outline" render={<Link to={tabs[1].href as "/"} />}>
                      <Settings2 aria-hidden />
                      {t("reqtrace.settings")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {rows && footer?.(rows)}
    </Page>
  );
}
