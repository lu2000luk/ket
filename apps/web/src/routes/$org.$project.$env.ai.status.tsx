// AI endpoint status (04 §25.4, #165): the overall status and, per provider, whether it is usable (and why not)
// with each target's breaker state, uptime over 30 min and 30 days, traffic and incidents (ai_status.get); then a
// model's endpoints (`?model=`, an alias or direct model, picked from the project's aliases) with 30-day uptime
// bars from the 5-minute buckets, latency, throughput, context and pricing (ai_endpoints.list buckets: true).
import { createFileRoute } from "@tanstack/react-router";
import { Ago, Mono } from "@/components/ai-obs/parts";
import { Choice } from "@/components/data/parts";
import { useUrlFilter } from "@/components/filter-bar";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Input } from "@/components/ui/input";
import { type Endpoint, fmtMs, foldUptime, type StatusProvider } from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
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
        title={t("aio.status_title")}
        description={t("aio.status_body")}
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
  return (
    <Panel className="overflow-hidden">
      <div className="flex flex-wrap items-center gap-3 border-b px-4 py-3">
        <h3 className="font-medium text-body">{p.slug}</h3>
        <span className="text-meta text-muted-foreground">{p.api_type}</span>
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
      {(p.targets ?? []).length === 0 ? (
        <p className="px-4 py-3 text-meta text-muted-foreground">{t("aio.no_targets")}</p>
      ) : (
        <div className="overflow-x-auto">
          <table
            className="w-full border-collapse text-body"
            aria-label={t("aio.targets_of", { provider: p.slug ?? "" })}
          >
            <thead>
              <tr className="text-micro text-muted-foreground">
                <th className="h-8 whitespace-nowrap border-b bg-muted px-4 text-start font-medium">
                  {t("aio.model")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-3 text-start font-medium">
                  {t("aio.breaker")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-3 text-end font-medium">
                  {t("aio.uptime_30m")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-3 text-end font-medium">
                  {t("aio.uptime_30d")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-3 text-end font-medium">
                  {t("aio.requests_30d")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-3 text-end font-medium">
                  {t("aio.factor")}
                </th>
                <th className="h-8 whitespace-nowrap border-b bg-muted px-4 text-start font-medium">
                  {t("aio.last_incident")}
                </th>
              </tr>
            </thead>
            <tbody>
              {(p.targets ?? []).map((tg) => {
                const last = [...(tg.incidents ?? [])].sort((a, b) =>
                  String(b.started_at).localeCompare(String(a.started_at)),
                )[0];
                return (
                  <tr key={tg.upstream_model} className="h-(--row-h) border-b last:border-0">
                    <td className="px-4">
                      <Mono>{tg.upstream_model}</Mono>
                    </td>
                    <td className="px-3">
                      <StatusBadge
                        status={tg.state === "closed" ? "operational" : tg.state}
                        label={tg.state?.replace(/_/g, " ")}
                      />
                    </td>
                    <td className="px-3 text-end tabular-nums">{up(tg.uptime_last_30m)}</td>
                    <td className="px-3 text-end tabular-nums">{up(tg.uptime_last_30d)}</td>
                    <td className="px-3 text-end tabular-nums">
                      {formatNumber(tg.requests_last_30d ?? 0)}
                    </td>
                    <td className="px-3 text-end tabular-nums">
                      {tg.factor == null ? "–" : tg.factor.toFixed(2)}
                    </td>
                    <td className="px-4 text-meta text-muted-foreground">
                      {last ? (
                        <span>
                          {last.kind?.replace(/_/g, " ")} · <Ago iso={last.started_at} />
                          {last.duration_ms != null && ` · ${fmtMs(last.duration_ms)}`}
                          {(tg.incidents?.length ?? 0) > 1 &&
                            ` (+${(tg.incidents?.length ?? 1) - 1})`}
                        </span>
                      ) : (
                        t("aio.none")
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </Panel>
  );
}

function Endpoints() {
  const { env, project } = Route.useRouteContext();
  const aliases = useOpQuery<{ aliases?: { slug?: string }[] }>("ai_aliases.list", {
    project_id: project.id,
    limit: 200,
  });
  const [modelParam, setModel] = useUrlFilter("model");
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
          <Input
            size="sm"
            className="w-56 font-mono text-mono"
            aria-label={t("aio.model")}
            placeholder={t("aio.model_placeholder")}
            defaultValue={modelParam ?? ""}
            onBlur={(e) => setModel(e.target.value.trim() || undefined)}
          />
        )
      }
    >
      {!model ? (
        <Panel>
          <EmptyState variant="no-results" title={t("aio.pick_model")} />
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
        <h3 className="min-w-0 flex-1 truncate font-medium text-body">{e.name}</h3>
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
                className={cn(
                  "h-full flex-1 rounded-[1px]",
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
