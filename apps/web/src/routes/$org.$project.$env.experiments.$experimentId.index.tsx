// Results of an experiment (05 §8.4): the readout's verdict and summary first, then the trust checks (units per
// variant, sample ratio, multi-exposed units, run time) as KPIs, the result's banners, and one table per metric
// grouped by role (primary, secondary, guardrails) with effects and intervals on a shared scale. "Analyze now" runs
// `experiments.analyze`; otherwise the scheduled analysis refreshes it.
import { createFileRoute } from "@tanstack/react-router";
import { RefreshCw } from "lucide-react";
import { MetricTable, VerdictCard } from "@/components/experiments/results";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel, Section } from "@/components/page";
import { EmptyState, KpiStripSkeleton, ListSkeleton, QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  daysBetween,
  type Experiment,
  type Metric,
  type Readout,
  type ResultBody,
} from "@/lib/experiments";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/experiments/$experimentId/")({
  component: Results,
});

interface ResultsOut {
  results: { computed_at: string; window_end: string; result: ResultBody }[];
}

const ROLES = ["primary", "secondary", "guardrail"] as const;
const BANNER = { error: "error", warning: "warning", info: "info" } as const;

function Results() {
  const { project, env } = Route.useRouteContext();
  const { experimentId } = Route.useParams();
  const e = useOpQuery<Experiment>("experiments.get", { env_id: env.id, id: experimentId })
    .data as Experiment;
  const ref = { env_id: env.id, id: experimentId };
  const results = useOpQuery<ResultsOut>("experiments.results", { ...ref, limit: 1 });
  const readout = useOpQuery<Readout>("experiments.readout", ref, {
    enabled: e.status !== "draft",
  });
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const analyze = useOpMutation("experiments.analyze", {
    onSuccess: () => toast.success(t("exp.analyzed")),
    onError: (err) => toast.error(err),
  });
  const canAnalyze = can(project, "experiments:write") && e.status !== "draft";
  const name = (id: string, key: string) =>
    metrics.data?.metrics.find((m) => m.id === id)?.name ?? key;

  if (e.status === "draft")
    return (
      <Panel>
        <EmptyState
          title={t("exp.draft_title")}
          description={t("exp.draft_body", { flag: e.flag_key ?? "", rule: e.rule_id })}
        />
      </Panel>
    );
  if (results.isError)
    return <QueryError error={results.error} retry={() => results.refetch()} className="" />;
  if (results.isPending || readout.isLoading)
    return (
      <div className="flex flex-col gap-6" aria-busy>
        <KpiStripSkeleton count={4} />
        <ListSkeleton rows={4} />
      </div>
    );

  const latest = results.data.results[0];
  const analyzeButton = canAnalyze && (
    <Button variant="outline" loading={analyze.isPending} onClick={() => analyze.mutate(ref)}>
      <RefreshCw aria-hidden />
      {t("exp.analyze")}
    </Button>
  );
  if (!latest)
    return (
      <Panel>
        <EmptyState
          title={t("exp.no_results")}
          description={t("exp.no_results_body")}
          action={analyzeButton || undefined}
        />
      </Panel>
    );

  const r = latest.result;
  const units = r.srm?.units ?? {};
  const total = Object.values(units).reduce((a, n) => a + n, 0);

  return (
    <div className="flex min-w-0 flex-col gap-8">
      {readout.data && (
        <VerdictCard
          readout={readout.data}
          actions={
            <div className="flex items-center gap-3">
              <time
                className="text-meta text-muted-foreground"
                dateTime={latest.computed_at}
                title={formatDateTime(latest.computed_at)}
              >
                {t("exp.computed", { when: formatAgo(latest.computed_at) })}
              </time>
              {analyzeButton}
            </div>
          }
        />
      )}

      <KpiStrip label={t("exp.trust")}>
        <KpiCard
          compare={false}
          label={t("exp.units_total")}
          value={total}
          footer={
            <span className="truncate text-meta text-muted-foreground tabular-nums">
              {Object.entries(units)
                .map(([v, n]) => `${v} ${formatNumber(n)}`)
                .join(" · ")}
            </span>
          }
        />
        <KpiCard
          compare={false}
          label={t("exp.srm")}
          value={r.srm?.p ?? null}
          format={(p) => p.toFixed(3)}
          exact={(p) => String(p)}
          footer={
            <span
              className={
                r.srm?.ok === false
                  ? "text-destructive-foreground text-meta"
                  : "text-meta text-muted-foreground"
              }
            >
              {r.srm?.ok === false ? t("exp.srm_bad") : t("exp.srm_ok")}
            </span>
          }
        />
        <KpiCard compare={false} label={t("exp.multi_exposed")} value={r.multi_exposed ?? 0} />
        <KpiCard
          compare={false}
          label={t("exp.running_for")}
          value={daysBetween(e.started_at, e.stopped_at)}
          format={(n) => t("exp.days_n", { n })}
        />
      </KpiStrip>

      {(r.banners ?? []).length > 0 && (
        <div className="flex flex-col gap-2">
          {(r.banners ?? []).map((b) => (
            <Alert key={`${b.code}-${b.message}`} variant={BANNER[b.level]}>
              <AlertTitle>{t(`exp.banner_${b.level}` as MessageKey)}</AlertTitle>
              <AlertDescription>{b.message}</AlertDescription>
            </Alert>
          ))}
        </div>
      )}

      {ROLES.map((role) => {
        const ms = r.metrics.filter((m) => m.role === role);
        if (ms.length === 0) return null;
        return (
          <Section
            key={role}
            title={t(`exp.role_${role}` as MessageKey)}
            description={t(`exp.role_${role}_help` as MessageKey)}
          >
            <div className="flex flex-col gap-4">
              {ms.map((m) => (
                <MetricTable
                  key={m.metric}
                  metric={m}
                  name={name(m.metric, m.key)}
                  control={r.control}
                />
              ))}
            </div>
          </Section>
        );
      })}
      <p className="text-meta text-muted-foreground">
        {t("exp.method", {
          engine: t(`exp.engine_${e.analysis.engine ?? "frequentist"}` as MessageKey),
          alpha: String(e.analysis.alpha ?? 0.05),
          sequential: e.analysis.sequential === false ? t("exp.fixed") : t("exp.sequential_short"),
          window: formatDateTime(latest.window_end),
        })}
      </p>
    </div>
  );
}
