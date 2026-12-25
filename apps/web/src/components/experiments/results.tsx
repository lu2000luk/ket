// Experiment results (05 §8.4): the readout's verdict, and per metric a table of variants with the effect and its
// interval drawn on one shared scale around zero (Eppo/GrowthBook-like), so wins, losses and noise read at a glance.
import { CircleCheck, CircleHelp, CircleX, ShieldAlert, TriangleAlert } from "lucide-react";
import type { ReactNode } from "react";
import { Panel } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import {
  type ExperimentStatus as ExperimentStatusName,
  formatEffect,
  formatMean,
  intervalOf,
  intervalScale,
  type MetricResult,
  type Readout,
  type VariantStat,
} from "@/lib/experiments";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const STATUS_TONE = {
  draft: "neutral",
  running: "info",
  stopped: "warning",
  concluded: "success",
  archived: "neutral",
} as const;

export function ExperimentStatus({ status }: { status: ExperimentStatusName }) {
  return <StatusBadge tone={STATUS_TONE[status]} label={t(`exp.status_${status}` as MessageKey)} />;
}

const VERDICT = {
  ship: { icon: CircleCheck, tone: "text-success" },
  keep_control: { icon: CircleX, tone: "text-destructive-foreground" },
  guardrail_breached: { icon: ShieldAlert, tone: "text-destructive-foreground" },
  untrustworthy: { icon: TriangleAlert, tone: "text-warning-foreground" },
  inconclusive: { icon: CircleHelp, tone: "text-muted-foreground" },
  no_data: { icon: CircleHelp, tone: "text-muted-foreground" },
} as const;

export function VerdictCard({ readout: r, actions }: { readout: Readout; actions?: ReactNode }) {
  const v = VERDICT[r.verdict];
  const Icon = v.icon;
  const variant = r.shipped_variant ?? r.recommended_variant;
  return (
    <Panel className="flex flex-col gap-3 p-4 sm:flex-row sm:items-start">
      <Icon aria-hidden className={cn("size-6 shrink-0", v.tone)} />
      <div className="flex min-w-0 flex-1 flex-col gap-1">
        <h2 className="text-section">
          {r.shipped_variant
            ? t("exp.verdict_shipped", { variant: r.shipped_variant })
            : t(`exp.verdict_${r.verdict}` as MessageKey, { variant: variant ?? "" })}
        </h2>
        <p className="whitespace-pre-line break-words text-body text-muted-foreground">
          {r.summary}
        </p>
      </div>
      {actions && <div className="flex shrink-0 flex-wrap gap-2">{actions}</div>}
    </Panel>
  );
}

const OUTCOME_TONE = { win: "success", loss: "error", inconclusive: "neutral" } as const;

/** The interval of one treatment on the shared scale: a bar from lower to upper bound, a tick at the estimate. */
export function CiStrip({ stat, scale }: { stat: VariantStat; scale: number }) {
  const iv = intervalOf(stat);
  const pos = (x: number) => `${Math.min(100, Math.max(0, 50 + (x / scale) * 50))}%`;
  const good =
    stat.outcome === "win"
      ? "bg-success"
      : stat.outcome === "loss"
        ? "bg-destructive"
        : "bg-gray-500";
  const effect = stat.effect ?? stat.lift;
  return (
    <div
      className="relative h-5 min-w-24 flex-1"
      role="img"
      aria-label={t("exp.interval_of", {
        variant: stat.variant,
        low: formatEffect(iv?.[0]),
        high: formatEffect(iv?.[1]),
      })}
    >
      <span aria-hidden className="absolute inset-y-0 start-1/2 w-px bg-border" />
      {iv && (
        <span
          aria-hidden
          className={cn("absolute top-1/2 h-1.5 -translate-y-1/2 rounded-full opacity-70", good)}
          style={{ insetInlineStart: pos(iv[0]), width: `calc(${pos(iv[1])} - ${pos(iv[0])})` }}
        />
      )}
      {effect !== undefined && (
        <span
          aria-hidden
          className={cn(
            "absolute top-1/2 size-2.5 -translate-x-1/2 -translate-y-1/2 rounded-full border-2 border-card",
            good,
          )}
          style={{ insetInlineStart: pos(effect) }}
        />
      )}
    </div>
  );
}

export function MetricTable({
  metric: m,
  name,
  control,
}: {
  metric: MetricResult;
  name: string;
  control: string;
}) {
  const treatments = m.variants.filter((v) => v.variant !== control);
  const scale = intervalScale(treatments);
  const harmed = m.role === "guardrail" && treatments.some((v) => v.harm?.breached);
  return (
    <Panel>
      <section aria-label={name} className="flex flex-col">
        <div className="flex flex-wrap items-center gap-2 border-b px-4 py-3">
          <h3 className="min-w-0 truncate font-semibold text-body">{name}</h3>
          <code className="text-mono text-muted-foreground">{m.key}</code>
          <span className="text-meta text-muted-foreground">
            {m.direction === "decrease" ? t("exp.lower_better") : t("exp.higher_better")}
          </span>
          {harmed && (
            <StatusBadge tone="error" label={t("exp.guardrail_harmed")} className="ms-auto" />
          )}
        </div>
        <div className="overflow-x-auto">
          <table
            className="w-full min-w-[640px] table-fixed text-body"
            aria-label={t("exp.metric_table", { name })}
          >
            {/* fixed widths: every metric table on the page lines up column for column */}
            <colgroup>
              <col className="w-[22%] xl:w-[15%]" />
              <col className="w-[10%]" />
              <col className="w-[10%]" />
              <col className="w-[10%]" />
              <col />
              <col className="w-[8%]" />
              <col className="w-[20%] xl:w-[14%]" />
            </colgroup>
            <thead>
              <tr className="h-8 border-b text-micro text-muted-foreground uppercase">
                <th className="px-4 text-start font-medium">{t("exp.variant")}</th>
                <th className="px-3 text-end font-medium">{t("exp.units")}</th>
                <th className="px-3 text-end font-medium">{t("exp.mean")}</th>
                <th className="px-3 text-end font-medium">{t("exp.effect")}</th>
                <th className="px-3 text-start font-medium">{t("exp.interval")}</th>
                <th className="px-3 text-end font-medium">p</th>
                <th className="px-4 text-start font-medium">{t("exp.outcome")}</th>
              </tr>
            </thead>
            <tbody className="divide-y">
              {m.variants.map((v) => {
                const isControl = v.variant === control;
                const iv = intervalOf(v);
                return (
                  <tr key={v.variant} className="h-11">
                    <td className="px-4">
                      <span className="flex items-center gap-2">
                        <code className="text-mono">{v.variant}</code>
                        {isControl && (
                          <span className="text-meta text-muted-foreground">
                            {t("exp.control_short")}
                          </span>
                        )}
                      </span>
                    </td>
                    <td className="px-3 text-end tabular-nums">{formatNumber(v.n)}</td>
                    <td className="px-3 text-end tabular-nums">{formatMean(v.mean, m.type)}</td>
                    <td
                      className={cn(
                        "px-3 text-end font-medium tabular-nums",
                        v.outcome === "win" && "text-success-foreground",
                        v.outcome === "loss" && "text-destructive-foreground",
                      )}
                    >
                      {isControl ? "—" : formatEffect(v.effect ?? v.lift)}
                    </td>
                    <td className="px-3">
                      {isControl ? null : (
                        <div className="flex items-center gap-3">
                          <CiStrip stat={v} scale={scale} />
                          <span className="hidden w-32 shrink-0 text-meta text-muted-foreground tabular-nums xl:inline">
                            {iv ? `${formatEffect(iv[0])} … ${formatEffect(iv[1])}` : ""}
                          </span>
                        </div>
                      )}
                    </td>
                    <td className="px-3 text-end text-meta tabular-nums">
                      {isControl
                        ? ""
                        : v.chance_to_win != null
                          ? t("exp.chance", { p: Math.round(v.chance_to_win * 100) })
                          : ((v.p_adjusted ?? v.p)?.toFixed(3) ?? "—")}
                    </td>
                    <td className="px-4">
                      {isControl ? null : v.error ? (
                        <StatusBadge tone="warning" label={t("exp.metric_error")} title={v.error} />
                      ) : v.outcome ? (
                        <StatusBadge
                          tone={OUTCOME_TONE[v.outcome]}
                          label={t(`exp.outcome_${v.outcome}` as MessageKey)}
                        />
                      ) : null}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </section>
    </Panel>
  );
}
