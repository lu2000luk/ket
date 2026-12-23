// `/traces` (12 §6.4): the environment's OpenTelemetry traces through otel_traces.list, newest first, with URL filters
// (service, errors, duration bucket, user), root-span search, the time range, the duration histogram (a bar sets
// the duration filter) and a live mode; a row opens the trace's waterfall. The Sources picker (21 §4.5) adds the peers
// and federated integrations: rows then come from obs.query with a Source column (the histogram stays Ket's own).

import { createFileRoute } from "@tanstack/react-router";
import { Search } from "lucide-react";
import { useEffect, useState } from "react";
import { useBounds } from "@/components/ai-obs/parts";
import { Bars } from "@/components/charts/bars";
import { ConnectButton } from "@/components/cloudflare/launcher";
import {
  FilterBar,
  type FilterDef,
  LiveButton,
  TimeRangePicker,
  ToggleChip,
  useUrlFilter,
  useUrlSearch,
} from "@/components/filter-bar";
import { NoMatch, OtlpSnippet, TracesGrid } from "@/components/otel/parts";
import {
  PartialNotice,
  SourcesPicker,
  useFederatedQuery,
  useObsSources,
} from "@/components/otel/sources";
import { Page, PageHeader, Panel } from "@/components/page";
import { ChartPanelSkeleton, EmptyState, NoAccess, QueryError } from "@/components/states";
import { Input } from "@/components/ui/input";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import {
  type FedTrace,
  fedTraceRow,
  fillBuckets,
  fmtDuration,
  type TracesPage,
  toTraceSearch,
} from "@/lib/otel";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/traces/")({
  component: TracesIndex,
});

const num = (v: unknown) => (typeof v === "string" && /^\d+$/.test(v) ? Number(v) : undefined);

function TracesIndex() {
  const { org, project, env } = Route.useRouteContext();
  const { search, set } = useUrlSearch();
  const bounds = useBounds("24h");
  const [live, setLive] = useState(false);
  const [q, setQ] = useUrlFilter("q");
  const [typed, setTyped] = useState(q ?? "");
  const debounced = useDebounced(typed);
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if (debounced !== (q ?? "")) setQ(debounced || undefined);
  }, [debounced]);

  // live mode leaves `to` open so each refetch reads up to the server's now
  const input: Record<string, unknown> = { env_id: env.id, from: bounds.from, limit: 50 };
  if (!live) input.to = bounds.to;
  if (typeof search.service === "string") input.service = search.service;
  if (q) input.q = q;
  if (search.errors === "1") input.errors = true;
  if (num(search.min_ms) !== undefined) input.min_duration_ms = num(search.min_ms);
  if (num(search.max_ms) !== undefined) input.max_duration_ms = num(search.max_ms);
  if (typeof search.user_id === "string") input.user_id = search.user_id;

  const pages = useOpPages<TracesPage>("otel_traces.list", input, {
    enabled: can(project, "analytics:read"),
    staleTime: live ? 0 : 15_000,
    refetchInterval: live ? 5000 : false,
  });
  const src = useObsSources(env.id, "traces", can(project, "analytics:read"));
  const fed = useFederatedQuery<{ traces: FedTrace[] }>(
    env.id,
    "trace_search",
    toTraceSearch(input),
    src.picked,
    { enabled: src.federated, live },
  );
  if (!can(project, "analytics:read")) return <NoAccess />;

  const first = pages.data?.pages[0];
  const rows = src.federated
    ? fed.data?.result.traces.map(fedTraceRow)
    : pages.data?.pages.flatMap((p) => p.traces);
  const services = first?.services ?? [];
  const hist = fillBuckets(first?.histogram ?? []);

  const filters: FilterDef[] = [
    {
      key: "service",
      label: t("otel.service"),
      options: [
        ...new Set([...services, ...(typeof search.service === "string" ? [search.service] : [])]),
      ].map((s) => ({ value: s, label: s })),
    },
    ...(search.user_id
      ? [
          {
            key: "user_id",
            label: t("otel.user"),
            options: [{ value: String(search.user_id), label: String(search.user_id) }],
          },
        ]
      : []),
  ];
  const filtered = ["service", "q", "errors", "min_ms", "max_ms", "user_id"].some(
    (k) => search[k] !== undefined,
  );
  const durationChip =
    search.min_ms !== undefined || search.max_ms !== undefined
      ? `${fmtDuration(num(search.min_ms) ?? 0)} – ${search.max_ms ? fmtDuration(num(search.max_ms) ?? 0) : "∞"}`
      : null;

  return (
    <Page>
      <PageHeader
        title={t("otel.traces_title")}
        actions={<LiveButton live={live} onChange={setLive} />}
      />
      {src.federated && fed.isError && !rows ? (
        <QueryError error={fed.error} retry={() => fed.refetch()} className="" />
      ) : pages.isError && !rows ? (
        <QueryError error={pages.error} retry={() => pages.refetch()} className="" />
      ) : (
        <>
          {pages.isPending && <ChartPanelSkeleton height={124} />}
          {hist.length > 0 && (
            <Panel className="px-4 pt-3 pb-2">
              <div className="mb-1 flex items-baseline justify-between gap-3 text-meta text-muted-foreground">
                <span>{t("otel.duration_chart")}</span>
                <span className="tabular-nums">
                  {t("otel.n_traces", { n: formatNumber(hist.reduce((a, b) => a + b.count, 0)) })}
                </span>
              </div>
              <Bars
                label={t("otel.duration_chart")}
                height={96}
                categories={hist.map((b) => fmtDuration(b.min_ms))}
                series={[{ label: t("otel.traces_title"), values: hist.map((b) => b.count) }]}
                onSelect={(i) =>
                  set({ min_ms: String(hist[i].min_ms), max_ms: String(hist[i].max_ms) })
                }
              />
            </Panel>
          )}
          {src.federated && <PartialNotice result={fed.data} />}
          <TracesGrid
            id="otel-traces"
            rows={rows}
            loading={src.federated ? fed.isPending : pages.isPending}
            paging={src.federated ? undefined : pages}
            sources={src.federated ? src.available : undefined}
            toolbar={
              <FilterBar filters={filters} end={<TimeRangePicker fallback="24h" />}>
                <SourcesPicker available={src.available} picked={src.picked} />
                <div className="relative">
                  <Search
                    aria-hidden
                    className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
                  />
                  <Input
                    size="sm"
                    value={typed}
                    onChange={(e) => setTyped(e.target.value)}
                    placeholder={t("otel.search_root")}
                    aria-label={t("otel.search_root")}
                    className="w-52 ps-6"
                  />
                </div>
                <ToggleChip
                  pressed={search.errors === "1"}
                  onPressedChange={(p) => set({ errors: p ? "1" : undefined })}
                >
                  {t("otel.with_errors")}
                </ToggleChip>
                {durationChip && (
                  <ToggleChip
                    pressed
                    onPressedChange={() => set({ min_ms: undefined, max_ms: undefined })}
                  >
                    {t("otel.duration")}: {durationChip}
                  </ToggleChip>
                )}
              </FilterBar>
            }
            empty={
              filtered ? (
                <NoMatch
                  title={t("otel.traces_none_match")}
                  onClear={() => {
                    setTyped("");
                    set({
                      service: undefined,
                      q: undefined,
                      errors: undefined,
                      min_ms: undefined,
                      max_ms: undefined,
                      user_id: undefined,
                    });
                  }}
                />
              ) : (
                <EmptyState
                  title={t("otel.traces_empty")}
                  action={
                    <OtlpSnippet>
                      <ConnectButton org={org} envId={env.id} size="sm">
                        {t("cf.from_workers")}
                      </ConnectButton>
                    </OtlpSnippet>
                  }
                />
              )
            }
          />
        </>
      )}
    </Page>
  );
}
