// AI requests log (08 §2.5 `/ai/requests`, 04 §18.2): the env's logged proxy requests newest first through
// ai_requests.list, with URL filters (status, log level, model, and the key / user / conversation / app scopes other
// pages link with), the time range, a live mode (5 s refetch) and a quick-look drawer; Enter or the drawer's link
// opens the full request page.
import { type InfiniteData, useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Radio, Search } from "lucide-react";
import { useEffect, useState } from "react";
import { Ago, aiBase, Cost, Mono, RequestDrawer, useBounds } from "@/components/ai-obs/parts";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  FilterBar,
  type FilterDef,
  TimeRangePicker,
  useUrlFilter,
  useUrlSearch,
} from "@/components/filter-bar";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { type AiRequest, fmtMs, REQUEST_STATUSES, requestStatus, tokensOf } from "@/lib/ai-obs";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/ai/requests/")({
  component: RequestsPage,
});

/** Search params that scope the log (set by links from keys, users, conversations and apps). */
const SCOPES = ["key_id", "user_id", "conversation_id", "app", "upstream_model"] as const;

/** The ai_requests.list input of the URL search. */
export function listInput(
  envId: string,
  search: Record<string, unknown>,
  bounds: { from: string; to: string },
) {
  const input: Record<string, unknown> = { env_id: envId, limit: 50, from: bounds.from };
  for (const k of ["status", "log_level", "requested_model", ...SCOPES])
    if (typeof search[k] === "string" && search[k] !== "") input[k] = search[k];
  return input;
}

function RequestsPage() {
  const { org, project, env } = Route.useRouteContext();
  const base = aiBase(org, project, env);
  const { search, set } = useUrlSearch();
  const bounds = useBounds("24h");
  const [model, setModel] = useUrlFilter("requested_model");
  const [typed, setTyped] = useState(model ?? "");
  const debounced = useDebounced(typed);
  // biome-ignore lint/correctness/useExhaustiveDependencies: only a typed change writes the URL
  useEffect(() => {
    if (debounced !== (model ?? "")) setModel(debounced || undefined);
  }, [debounced]);
  const [live, setLive] = useState(false);
  const [picked, setOpen] = useState<AiRequest | null>(null);
  const qc = useQueryClient();
  const input = listInput(env.id, search, bounds);

  const q = useOpPages<{ requests: AiRequest[]; next: string | null }>("ai_requests.list", input, {
    staleTime: live ? 0 : 15_000,
    refetchInterval: live ? 5000 : false,
  });
  const rows = q.data?.pages.flatMap((p) => p.requests ?? []);
  const open = picked && (rows?.find((r) => r.id === picked.id) ?? picked);
  // a live tick refetches every loaded page: drop back to the first one when live turns on
  const toggleLive = () => {
    if (!live)
      qc.setQueryData<InfiniteData<unknown, string | null>>(
        ["ai_requests.list", input, "pages"],
        (d) => d && { pages: d.pages.slice(0, 1), pageParams: d.pageParams.slice(0, 1) },
      );
    setLive(!live);
  };

  const filters: FilterDef[] = [
    {
      key: "status",
      label: t("aio.status"),
      options: REQUEST_STATUSES.map((s) => ({ value: s, label: s.replace(/_/g, " ") })),
    },
    {
      key: "log_level",
      label: t("aio.log_level"),
      options: [
        { value: "metadata", label: t("aio.log_metadata") },
        { value: "full", label: t("aio.log_full") },
      ],
    },
    // scopes only show as chips once a link set them
    ...SCOPES.filter((k) => search[k]).map((k) => ({
      key: k,
      label: t(`aio.scope_${k}`),
      options: [{ value: String(search[k]), label: String(search[k]) }],
    })),
  ];

  const columns: Column<AiRequest>[] = [
    {
      id: "model",
      header: t("aio.model"),
      cell: (r) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="min-w-24 truncate">{r.requested_model ?? "?"}</span>
          {r.upstream_model && r.upstream_model !== r.requested_model && (
            <span className="hidden truncate font-normal text-meta text-muted-foreground lg:inline">
              {r.provider_slug ? `${r.provider_slug} / ` : ""}
              {r.upstream_model}
            </span>
          )}
        </span>
      ),
      title: (r) => `${r.requested_model ?? ""} → ${r.upstream_model ?? ""}`,
    },
    {
      id: "status",
      header: t("aio.status"),
      cell: (r) => (
        <StatusBadge
          status={requestStatus(r)}
          title={r.error_code ?? (r.http_status ? `HTTP ${r.http_status}` : undefined)}
        />
      ),
    },
    {
      id: "kind",
      header: t("aio.kind"),
      cell: (r) => r.model_kind ?? "chat",
      defaultHidden: true,
    },
    {
      id: "tokens",
      header: t("aio.tokens"),
      numeric: true,
      cell: (r) => (
        <span title={r.usage_estimated ? t("aio.estimated") : undefined}>
          {r.usage_estimated && "≈ "}
          {formatNumber(tokensOf(r.usage))}
        </span>
      ),
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (r) => <Cost micros={r.cost_micros} />,
    },
    {
      id: "ttft",
      header: t("aio.ttft"),
      numeric: true,
      cell: (r) => fmtMs(r.ttft_ms),
      defaultHidden: true,
    },
    { id: "latency", header: t("aio.latency"), numeric: true, cell: (r) => fmtMs(r.latency_ms) },
    { id: "app", header: t("aio.app"), cell: (r) => r.app ?? "—", defaultHidden: true },
    {
      id: "user",
      header: t("aio.user"),
      cell: (r) => (r.user_id ? <Mono>{r.user_id}</Mono> : "—"),
      defaultHidden: true,
    },
    {
      id: "key",
      header: t("aio.key"),
      cell: (r) => (r.key_id ? <Mono>{r.key_id}</Mono> : "—"),
      defaultHidden: true,
    },
    {
      id: "ts",
      header: t("aio.time"),
      cell: (r) => <Ago iso={r.ts} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];

  const filtered = Object.keys(search).some(
    (k) => k !== "range" && k !== "metric" && search[k] !== undefined,
  );

  return (
    <Page>
      <PageHeader
        title={t("aio.requests_title")}
        description={t("aio.requests_body")}
        actions={
          <Button
            variant={live ? "secondary" : "outline"}
            size="sm"
            aria-pressed={live}
            onClick={toggleLive}
          >
            <Radio aria-hidden className={live ? "text-success-foreground" : undefined} />
            {live ? t("aio.live_on") : t("aio.live")}
          </Button>
        }
      />
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-requests"
          label={t("aio.requests_title")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={setOpen}
          toolbar={
            <FilterBar filters={filters} end={<TimeRangePicker fallback="24h" />}>
              <div className="relative">
                <Search
                  aria-hidden
                  className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
                />
                <Input
                  size="sm"
                  value={typed}
                  onChange={(e) => setTyped(e.target.value)}
                  placeholder={t("aio.search_model")}
                  aria-label={t("aio.search_model")}
                  className="w-52 ps-6"
                />
              </div>
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("aio.requests_none_match")}
                description={t("aio.requests_none_match_body")}
                action={
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={() => {
                      setTyped("");
                      set(Object.fromEntries(Object.keys(search).map((k) => [k, undefined])));
                    }}
                  >
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                title={t("aio.requests_empty")}
                description={t("aio.requests_empty_body")}
                action={
                  <code className="rounded-md border bg-muted px-2 py-1 font-mono text-mono">
                    POST /ai/v1/chat/completions
                  </code>
                }
              />
            )
          }
          footer={<LoadMore q={q} />}
        />
      )}
      <RequestDrawer
        request={open}
        href={(id) => `${base}/requests/${id}`}
        onClose={() => setOpen(null)}
      />
    </Page>
  );
}
