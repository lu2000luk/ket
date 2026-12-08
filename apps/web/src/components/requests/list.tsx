// The kept requests list (13 §19 `/requests`, `/admin/requests`): URL filters (type, source, status class, keep reason,
// linked record kind, errors, a minimum duration), the time range, a 5 s live mode and the id box that opens a pasted
// `req_…`, `air_…`, trace id or client request id.
import { Link, useNavigate } from "@tanstack/react-router";
import { Settings2 } from "lucide-react";
import { useState } from "react";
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
import type { OpName } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  KEEP_REASONS,
  LINK_KINDS,
  REQUEST_SOURCES,
  REQUEST_TYPES,
  type RequestTrace,
} from "@/lib/requests";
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

export function RequestsListPage({
  op,
  input: scope,
  tabs,
  detailBase,
  userHref,
}: {
  op: Extract<OpName, "request_traces.list" | "request_traces.list_instance">;
  /** the scope ids (`env_id` or `org_id`) */
  input: Record<string, unknown>;
  tabs: PageTab[];
  /** the detail pages' parent path (`…/requests`) */
  detailBase: string;
  userHref: ((userId: string) => string) | null;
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

  // live mode leaves `to` open so each refetch reads up to the server's now
  const input: Record<string, unknown> = { ...scope, from: bounds.from, limit: 50 };
  if (!live) input.to = bounds.to;
  for (const k of ["type", "source", "keep_reason", "link_kind"]) if (str(k)) input[k] = str(k);
  if (str("status_class")) input.status_class = Number(str("status_class"));
  if (str("min_ms")) input.min_duration_ms = Number(str("min_ms"));
  if (str("errors") === "1") input.has_error = true;
  for (const k of ["route", "model", "provider", "user_id", "key_id", "script_id", "op"])
    if (str(k)) input[k] = str(k);

  const pages = useOpPages<{ requests: RequestTrace[]; next: string | null }>(op, input, {
    staleTime: live ? 0 : 15_000,
    refetchInterval: live ? 5000 : false,
  });
  const rows = pages.data?.pages.flatMap((p) => p.requests);
  const open = (id: string) =>
    void navigate({ to: `${detailBase}/${encodeURIComponent(id)}` as "/" });

  const filters: FilterDef[] = [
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
    ...(["route", "model", "provider", "user_id", "key_id", "script_id", "op"] as const)
      .filter((k) => str(k))
      .map((k) => ({
        key: k,
        label: t(`reqtrace.filter.${k}`),
        options: [{ value: str(k) as string, label: str(k) as string }],
      })),
  ];
  const filtered = [
    ...KEYS,
    "route",
    "model",
    "provider",
    "user_id",
    "key_id",
    "script_id",
    "op",
  ].some((k) => search[k] !== undefined);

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
      {pages.isError && !rows ? (
        <QueryError error={pages.error} retry={() => pages.refetch()} className="" />
      ) : (
        <RequestsGrid
          id="requests"
          rows={rows}
          loading={pages.isPending}
          paging={pages}
          hrefOf={(r) => `${detailBase}/${r.request_id}`}
          userHref={userHref}
          toolbar={
            <FilterBar filters={filters} end={<TimeRangePicker fallback="24h" />}>
              <ToggleChip
                pressed={str("errors") === "1"}
                onPressedChange={(p) => set({ errors: p ? "1" : undefined })}
              >
                {t("reqtrace.errors_only")}
              </ToggleChip>
            </FilterBar>
          }
          empty={
            filtered ? (
              <NoMatch
                title={t("reqtrace.none_match")}
                onClear={() =>
                  set(
                    Object.fromEntries(
                      [
                        ...KEYS,
                        "route",
                        "model",
                        "provider",
                        "user_id",
                        "key_id",
                        "script_id",
                        "op",
                      ].map((k) => [k, undefined]),
                    ),
                  )
                }
              />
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
    </Page>
  );
}
