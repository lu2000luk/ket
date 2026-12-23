// `/logs` (12 §6.4): the environment's OpenTelemetry log records through otel_logs.search, newest first, with body
// search, minimum severity, service, a trace or span (`?trace_id=`, `?span_id=`, set by the trace page), attribute
// filters (`key=value` chips, and a Cloudflare ray id in the search box; `?res=` resource attributes, e.g. a node's `ket.krm.monitor`), the time range and a live mode; a row opens the record's drawer. The Sources picker
// (21 §4.5) adds the peers and federated integrations: rows then come from obs.query with a Source column.

import { createFileRoute } from "@tanstack/react-router";
import { Search, X } from "lucide-react";
import { useEffect, useState } from "react";
import { useBounds } from "@/components/ai-obs/parts";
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
import { LogsGrid, NoMatch, OtlpSnippet } from "@/components/otel/parts";
import {
  PartialNotice,
  SourcesPicker,
  useFederatedQuery,
  useObsSources,
} from "@/components/otel/sources";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Input } from "@/components/ui/input";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type FedLog, fedLogRow, type LogRecord, SEVERITIES, toLogSearch } from "@/lib/otel";
import { bareRay, isRay } from "@/lib/requests";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/logs")({
  component: LogsPage,
});

const KEYS = ["q", "severity", "service", "trace_id", "span_id", "attr", "res", "user_id"];

/** `?attr=` as `key=value` strings (one value or a list). */
function attrList(v: unknown): string[] {
  const list = Array.isArray(v) ? v : typeof v === "string" ? [v] : [];
  return list.filter((a): a is string => typeof a === "string" && a.includes("="));
}

function LogsPage() {
  const { org, project, env } = Route.useRouteContext();
  const { search, set } = useUrlSearch();
  const bounds = useBounds("1h");
  const [live, setLive] = useState(false);
  const [q, setQ] = useUrlFilter("q");
  const [typed, setTyped] = useState(q ?? "");
  const debounced = useDebounced(typed);
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if (debounced !== (q ?? "")) setQ(debounced || undefined);
  }, [debounced]);
  const [attrDraft, setAttrDraft] = useState("");
  const attrs = attrList(search.attr);
  const res = attrList(search.res);

  const str = (k: string) => (typeof search[k] === "string" ? (search[k] as string) : undefined);
  // live mode leaves `to` open so each refetch reads up to the server's now
  const input: Record<string, unknown> = { env_id: env.id, from: bounds.from, limit: 100 };
  if (!live) input.to = bounds.to;
  for (const k of ["severity", "service", "trace_id", "span_id", "user_id"])
    if (str(k)) input[k] = str(k);
  const pairs = (list: string[]) =>
    list.map((a) => {
      const i = a.indexOf("=");
      return { key: a.slice(0, i), value: a.slice(i + 1) };
    });
  // a pasted Cloudflare ray id finds the lines of its Worker runs, which name it in an attribute
  const ray = q && isRay(q) ? [{ key: "cloudflare.ray_id", value: bareRay(q) }] : [];
  if (q && ray.length === 0) input.q = q;
  if (attrs.length + ray.length > 0) input.attributes = [...pairs(attrs), ...ray];
  if (res.length > 0) input.resource = pairs(res);

  const src = useObsSources(env.id, "logs", can(project, "analytics:read"));
  // resource, span and user filters have no federated log_search form: keep the read on Ket's own logs
  const localOnly = res.length > 0 || !!str("span_id") || !!str("user_id");
  const federated = src.federated && !localOnly;
  const pages = useOpPages<{ logs: LogRecord[]; next: string | null }>("otel_logs.search", input, {
    enabled: can(project, "analytics:read") && !federated,
    staleTime: live ? 0 : 15_000,
    refetchInterval: live ? 5000 : false,
  });
  const fed = useFederatedQuery<{ logs: FedLog[] }>(
    env.id,
    "log_search",
    toLogSearch(input),
    src.picked,
    { enabled: federated, live },
  );
  if (!can(project, "analytics:read")) return <NoAccess />;

  const rows = federated
    ? fed.data?.result.logs.map(fedLogRow)
    : pages.data?.pages.flatMap((p) => p.logs);
  const failed = federated ? fed : pages;
  const services = [
    ...new Set([
      ...(rows ?? []).map((r) => r.service),
      ...(str("service") ? [str("service") as string] : []),
    ]),
  ]
    .filter(Boolean)
    .sort();
  const filters: FilterDef[] = [
    {
      key: "severity",
      label: t("otel.min_severity"),
      options: SEVERITIES.map((s) => ({ value: s, label: `≥ ${s}` })),
    },
    {
      key: "service",
      label: t("otel.service"),
      options: services.map((s) => ({ value: s, label: s })),
    },
  ];
  const filtered = KEYS.some((k) => search[k] !== undefined);
  const addAttr = () => {
    const a = attrDraft.trim();
    if (!a.includes("=") || a.startsWith("=") || attrs.includes(a)) return;
    set({ attr: [...attrs, a] as never });
    setAttrDraft("");
  };
  const dropAttr = (a: string) => {
    const rest = attrs.filter((x) => x !== a);
    set({ attr: (rest.length ? rest : undefined) as never });
  };
  const dropRes = (a: string) => {
    const rest = res.filter((x) => x !== a);
    set({ res: (rest.length ? rest : undefined) as never });
  };

  return (
    <Page>
      <PageHeader
        title={t("otel.logs_title")}
        actions={<LiveButton live={live} onChange={setLive} />}
      />
      {failed.isError && !rows ? (
        <QueryError error={failed.error} retry={() => failed.refetch()} className="" />
      ) : (
        <>
          {federated && <PartialNotice result={fed.data} />}
          <LogsGrid
            id="otel-logs"
            rows={rows}
            loading={federated ? fed.isPending : pages.isPending}
            paging={federated ? undefined : pages}
            sources={federated ? src.available : undefined}
            toolbar={
              <FilterBar filters={filters} end={<TimeRangePicker fallback="1h" />}>
                {!localOnly && <SourcesPicker available={src.available} picked={src.picked} />}
                <div className="relative">
                  <Search
                    aria-hidden
                    className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
                  />
                  <Input
                    size="sm"
                    value={typed}
                    onChange={(e) => setTyped(e.target.value)}
                    placeholder={t("otel.search_logs")}
                    aria-label={t("otel.search_logs")}
                    className="w-40 ps-6 lg:w-52"
                  />
                </div>
                <Input
                  size="sm"
                  value={attrDraft}
                  onChange={(e) => setAttrDraft(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key === "Enter") {
                      e.preventDefault();
                      addAttr();
                    }
                  }}
                  placeholder="key=value"
                  aria-label={t("otel.attribute_filter")}
                  className="w-36 font-mono"
                />
                {(["trace_id", "span_id"] as const).map(
                  (k) =>
                    str(k) && (
                      <ToggleChip key={k} pressed onPressedChange={() => set({ [k]: undefined })}>
                        {k === "trace_id" ? t("otel.trace") : t("otel.span")}:{" "}
                        <span className="font-mono">{(str(k) as string).slice(0, 12)}</span>
                        <X aria-hidden className="size-3" />
                      </ToggleChip>
                    ),
                )}
                {attrs.map((a) => (
                  <ToggleChip key={a} pressed onPressedChange={() => dropAttr(a)}>
                    <span className="font-mono">{a}</span>
                    <X aria-hidden className="size-3" />
                  </ToggleChip>
                ))}
                {res.map((a) => (
                  <ToggleChip key={`r:${a}`} pressed onPressedChange={() => dropRes(a)}>
                    {t("otel.resource")}: <span className="font-mono">{a}</span>
                    <X aria-hidden className="size-3" />
                  </ToggleChip>
                ))}
              </FilterBar>
            }
            empty={
              filtered ? (
                <NoMatch
                  title={t("otel.logs_none_match")}
                  onClear={() => {
                    setTyped("");
                    set(Object.fromEntries(KEYS.map((k) => [k, undefined])));
                  }}
                />
              ) : (
                <EmptyState
                  title={t("otel.logs_empty")}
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
