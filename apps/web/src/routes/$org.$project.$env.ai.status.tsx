// AI endpoint status (04 §25.4, #165): the overall status and, per provider, whether it is usable (and why not)
// with each target's breaker state, uptime over 30 min and 30 days, traffic and incidents (ai_status.get); then a
// model's endpoints (`?model=`, an alias or direct model, picked from the project's aliases) with 30-day uptime
// bars from the 5-minute buckets, latency, throughput, context and pricing (ai_endpoints.list buckets: true).

import { createFileRoute, Link } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import { Ago, Mono } from "@/components/ai-obs/parts";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { KindLabel } from "@/components/kind-label";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  type Endpoint,
  fmtMs,
  foldUptime,
  type StatusProvider,
  type StatusTarget,
} from "@/lib/ai-obs";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/status")({ component: StatusPage });

const up = (n: number | null | undefined) =>
  n == null ? "–" : `${n >= 99.995 ? "100" : n.toFixed(2)}%`;
/** ai_endpoints status codes: 0 healthy, -1 degraded, -2 half-open, -3 open. */
const endpointStatus = (s?: number) =>
  s === 0
    ? "operational"
    : s === -1
      ? "degraded"
      : s === -2
        ? "half_open"
        : s === -3
          ? "open"
          : undefined;
/** An uptime bar's height: full at 99 %+, then at most 65 %, down to a 20 % stub at 80 % uptime or less. */
export const barHeight = (b: number | null) =>
  b == null || b >= 0.99 ? "100%" : `${Math.round(20 + Math.max(0, b - 0.8) * 237)}%`;
const perMillion = (v: string | null | undefined) =>
  v == null || v === "" ? "–" : `$${(Number(v) * 1e6).toFixed(Number(v) * 1e6 < 1 ? 3 : 2)}`;

function StatusPage() {
  const { env } = Route.useRouteContext();
  const q = useOpQuery<{ status?: string; providers?: StatusProvider[] }>(
    "ai_status.get",
    { env_id: env.id },
    { refetchInterval: 30_000 },
  );
  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        title={t("aio.status_title")}
        meta={
          q.data?.status && (
            <StatusBadge
              status={q.data.status}
              label={t(`aio.overall_${q.data.status}` as "aio.overall_operational")}
            />
          )
        }
      />
      <Section title={t("aio.providers")} description={t("aio.providers_body")}>
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : !q.data ? (
          <Panel className="p-4">
            <ListSkeleton rows={6} />
          </Panel>
        ) : (q.data.providers ?? []).length === 0 ? (
          <Panel>
            <EmptyState title={t("aio.no_providers")} description={t("aio.no_providers_body")} />
          </Panel>
        ) : (
          <div className="flex flex-col gap-4">
            {(q.data.providers ?? []).map((p) => (
              <ProviderCard key={p.provider_id} p={p} />
            ))}
          </div>
        )}
      </Section>
      <Endpoints />
    </Page>
  );
}

function ProviderCard({ p }: { p: StatusProvider }) {
  const columns: Column<StatusTarget>[] = [
    {
      id: "model",
      header: t("aio.model"),
      cell: (tg) => <Mono>{tg.upstream_model}</Mono>,
      title: (tg) => tg.upstream_model,
      className: "min-w-40",
    },
    {
      id: "breaker",
      header: t("aio.breaker"),
      cell: (tg) => (
        <StatusBadge
          status={tg.state === "closed" ? "operational" : tg.state}
          label={tg.state?.replace(/_/g, " ")}
        />
      ),
    },
    {
      id: "up30m",
      header: t("aio.uptime_30m"),
      numeric: true,
      cell: (tg) => up(tg.uptime_last_30m),
    },
    {
      id: "up30d",
      header: t("aio.uptime_30d"),
      numeric: true,
      cell: (tg) => up(tg.uptime_last_30d),
    },
    {
      id: "requests",
      header: t("aio.requests_30d"),
      numeric: true,
      cell: (tg) => formatNumber(tg.requests_last_30d ?? 0),
      // below lg the model name keeps its room; traffic and factor come back on wide screens
      className: "hidden lg:table-cell",
    },
    {
      id: "factor",
      header: t("aio.factor"),
      numeric: true,
      cell: (tg) => (tg.factor == null ? "–" : tg.factor.toFixed(2)),
      className: "hidden lg:table-cell",
    },
    {
      id: "incident",
      header: t("aio.last_incident"),
      cell: (tg) => {
        const last = [...(tg.incidents ?? [])].sort((a, b) =>
          String(b.started_at).localeCompare(String(a.started_at)),
        )[0];
        return last ? (
          <span className="text-meta text-muted-foreground">
            {last.kind?.replace(/_/g, " ")} · <Ago iso={last.started_at} />
            {last.duration_ms != null && ` · ${fmtMs(last.duration_ms)}`}
            {(tg.incidents?.length ?? 0) > 1 && ` (+${(tg.incidents?.length ?? 1) - 1})`}
          </span>
        ) : (
          <span className="text-meta text-muted-foreground">{t("aio.none")}</span>
        );
      },
    },
  ];
  return (
    <div className="flex flex-col gap-2">
      <div className="flex flex-wrap items-center gap-3">
        <h3 className="font-medium text-body">{p.slug}</h3>
        {/* the api type only adds something when the provider slug is not already it */}
        {p.api_type && p.api_type !== p.slug && (
          <KindLabel set="ai_api" value={p.api_type} className="text-meta text-muted-foreground" />
        )}
        <StatusBadge
          status={p.usable === false ? "disabled" : p.status}
          label={p.usable === false ? t("aio.unusable") : undefined}
        />
        {p.unusable_reason && (
          <span className="text-meta text-muted-foreground">
            {p.unusable_reason.replace(/_/g, " ")}
          </span>
        )}
      </div>
      <DataGrid
        controls={false}
        label={t("aio.targets_of", { provider: p.slug ?? "" })}
        columns={columns}
        rows={p.targets ?? []}
        rowKey={(tg) => tg.upstream_model ?? ""}
        empty={<p className="px-3 py-3 text-meta text-muted-foreground">{t("aio.no_targets")}</p>}
      />
    </div>
  );
}

function Endpoints() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const aliases = useOpQuery<{ aliases?: { slug?: string }[] }>("ai_aliases.list", {
    project_id: project.id,
    limit: 200,
  });
  const [modelParam, setModel] = useUrlFilter("model");
  const [draft, setDraft] = useState(modelParam ?? "");
  const slugs = (aliases.data?.aliases ?? []).map((a) => a.slug).filter(Boolean) as string[];
  const model = modelParam ?? slugs[0];
  const q = useOpQuery<{ data?: { id?: string; description?: string; endpoints?: Endpoint[] } }>(
    "ai_endpoints.list",
    { env_id: env.id, model: model ?? "", buckets: true },
    { enabled: !!model },
  );
  const eps = q.data?.data?.endpoints ?? [];
  return (
    <Section
      title={t("aio.endpoints")}
      description={t("aio.endpoints_body")}
      actions={
        slugs.length > 0 ? (
          <Choice
            label={t("aio.model")}
            value={model ?? ""}
            options={[...new Set([...(model ? [model] : []), ...slugs])].map((s) => ({
              value: s,
              label: s,
            }))}
            onChange={(v) => setModel(v)}
          />
        ) : (
          // applied on leaving the field or Enter, not per keystroke
          <form
            className="w-56"
            onSubmit={(e) => {
              e.preventDefault();
              setModel(draft.trim() || undefined);
            }}
          >
            <ModelCombobox
              size="sm"
              label={t("aio.model")}
              placeholder={t("aio.model_placeholder")}
              value={draft}
              onChange={setDraft}
              onBlur={() => setModel(draft.trim() || undefined)}
            />
          </form>
        )
      }
    >
      {!model ? (
        <Panel>
          <EmptyState variant="no-results" title={t("aio.pick_model")} />
        </Panel>
      ) : q.error instanceof ApiError && q.error.code === "unknown_model" ? (
        // an alias without targets in this env is a setup state, not a failure
        <Panel>
          <EmptyState
            title={t("aio.alias_no_targets", { alias: model })}
            action={
              <Button
                size="sm"
                render={
                  <Link
                    to="/$org/$project/$env/ai/models/$alias"
                    params={{ ...params, alias: model }}
                  />
                }
              >
                <Plus aria-hidden />
                {t("aio.add_targets")}
              </Button>
            }
          />
        </Panel>
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : !q.data ? (
        <Panel className="p-4">
          <ListSkeleton rows={4} />
        </Panel>
      ) : eps.length === 0 ? (
        <Panel>
          <EmptyState variant="no-results" title={t("aio.no_endpoints")} />
        </Panel>
      ) : (
        <div className="flex flex-col gap-4">
          {eps.map((e) => (
            <EndpointCard key={e.name} e={e} />
          ))}
        </div>
      )}
    </Section>
  );
}

function EndpointCard({ e }: { e: Endpoint }) {
  const bars = foldUptime(e.ket?.uptime_buckets, 90);
  const d30 = e.ket?.last_30d;
  return (
    <Panel className="flex flex-col gap-4 p-4">
      <div className="flex flex-wrap items-center gap-3">
        <h3 className="flex min-w-0 flex-1 items-baseline gap-2 font-medium text-body">
          <span className="truncate">{e.provider_name ?? e.name}</span>{" "}
          {e.provider_name && e.ket?.upstream_model && (
            <span className="truncate font-normal font-mono text-mono text-muted-foreground">
              {e.ket.upstream_model}
            </span>
          )}
        </h3>
        <StatusBadge status={endpointStatus(e.status)} />
      </div>
      {bars.length > 0 && (
        <div className="flex flex-col gap-1">
          <div
            role="img"
            aria-label={t("aio.uptime_bars", { uptime: up(d30?.uptime) })}
            className="flex h-8 items-end gap-px"
          >
            {bars.map((b, i) => (
              <span
                // biome-ignore lint/suspicious/noArrayIndexKey: positional buckets
                key={i}
                title={b == null ? t("aio.no_traffic") : `${(b * 100).toFixed(2)}%`}
                // height as well as colour: a bad bucket is short, so it reads without colour vision
                style={{ height: barHeight(b) }}
                className={cn(
                  "flex-1 rounded-[1px]",
                  b == null
                    ? "bg-muted"
                    : b >= 0.99
                      ? "bg-success"
                      : b >= 0.95
                        ? "bg-warning"
                        : "bg-destructive",
                )}
              />
            ))}
          </div>
          <div className="flex justify-between text-meta text-muted-foreground">
            <span>{t("aio.days_ago", { n: 30 })}</span>
            <span>{t("aio.uptime_value", { uptime: up(d30?.uptime) })}</span>
            <span>{t("aio.now")}</span>
          </div>
        </div>
      )}
      <dl className="grid grid-cols-2 gap-x-6 gap-y-3 sm:grid-cols-3 lg:grid-cols-6">
        {(
          [
            [t("aio.uptime_30m"), up(e.uptime_last_30m)],
            [t("aio.ttft_30m"), fmtMs(e.latency_last_30m)],
            [
              t("aio.throughput"),
              e.throughput_last_30m == null
                ? "–"
                : t("aio.tps", { n: Math.round(e.throughput_last_30m) }),
            ],
            [t("aio.context"), e.context_length ? formatNumber(e.context_length) : "–"],
            [t("aio.price_in"), perMillion(e.pricing?.prompt)],
            [t("aio.price_out"), perMillion(e.pricing?.completion)],
          ] as const
        ).map(([l, v]) => (
          <div key={l} className="flex min-w-0 flex-col gap-0.5">
            <dt className="text-meta text-muted-foreground">{l}</dt>
            <dd className="font-medium tabular-nums">{v}</dd>
          </div>
        ))}
      </dl>
      <p className="text-meta text-muted-foreground tabular-nums">
        {t("aio.endpoint_30d", {
          requests: formatNumber(d30?.requests ?? 0),
          errors: formatNumber(d30?.errors ?? 0),
          weight: e.ket?.weight ?? 100,
          priority: e.ket?.priority ?? 0,
        })}
      </p>
    </Panel>
  );
}
