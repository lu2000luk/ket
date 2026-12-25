// <Funnel> (08 §2.1): conversion per step as columns (one bar per breakdown value), with counts, overall and
// step conversion, drop-off and median time from the previous step. Each step is a button when `onSelect` is set
// (save the users who reached or dropped off as a cohort).

import { t } from "@/lib/i18n";
import type { FunnelSteps } from "@/lib/insights/types";
import { fmtDuration, fmtNumber, fmtRatio } from "./format";
import { colorAt, useChartColors } from "./palette";
import { PointMenu, pointIndex } from "./point-menu";
import { Legend } from "./time-series";

export function Funnel({
  results,
  label,
  describedBy,
  onSelect,
}: {
  results: FunnelSteps[];
  label: string;
  describedBy?: string;
  onSelect?: (step: number, breakdown: string | null) => void;
}) {
  const colors = useChartColors();
  const steps = results[0]?.steps ?? [];
  const many = results.length > 1;
  return (
    <div className="flex flex-col gap-3">
      <PointMenu
        render={<ol />}
        point={(at) => {
          const p = pointIndex(at);
          if (p === null) return null;
          const i = Math.floor(p / results.length);
          const r = results[p % results.length];
          const st = r.steps[i];
          return {
            title: r.breakdown ? `${steps[i].label} · ${r.breakdown}` : steps[i].label,
            values: [
              { label: t("funnel.users"), text: fmtNumber(st?.count ?? 0) },
              { label: t("funnel.conversion"), text: fmtRatio(st?.conversion_rate) },
            ],
            onSelect: onSelect && (() => onSelect(i, r.breakdown)),
          };
        }}
        className="fade-edges flex gap-3 overflow-x-auto rounded-md pb-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
        // a horizontal scroller must be keyboard-scrollable
        tabIndex={0}
        aria-label={label}
        aria-describedby={describedBy}
      >
        {steps.map((s, i) => (
          <li key={`${s.step}-${s.event}`} className="flex min-w-28 flex-1 flex-col gap-2">
            <div className="truncate font-medium text-sm" title={s.label}>
              {i + 1}. {s.label}
            </div>
            <div className="flex h-48 items-end gap-1 rounded-md bg-muted/40 p-1">
              {results.map((r, k) => {
                const st = r.steps[i];
                const rate = st?.conversion_rate ?? 0;
                const bar = (
                  <span
                    key="bar"
                    className="block w-full rounded-sm"
                    style={{
                      height: `${Math.max(rate * 100, 1)}%`,
                      background: colorAt(colors, k),
                    }}
                  />
                );
                const name = t("funnel.step_label", {
                  step: i + 1,
                  label: s.label,
                  breakdown: r.breakdown ?? "",
                  count: fmtNumber(st?.count ?? 0),
                  rate: fmtRatio(st?.conversion_rate),
                });
                return onSelect ? (
                  <button
                    type="button"
                    data-point={i * results.length + k}
                    key={r.breakdown ?? "$all"}
                    className="flex h-full flex-1 items-end rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring"
                    aria-label={name}
                    onClick={() => onSelect(i, r.breakdown)}
                  >
                    {bar}
                  </button>
                ) : (
                  <span
                    data-point={i * results.length + k}
                    key={r.breakdown ?? "$all"}
                    className="flex h-full flex-1 items-end"
                    title={name}
                  >
                    {bar}
                  </span>
                );
              })}
            </div>
            {many && (
              <ul className="flex flex-col gap-0.5 text-xs">
                {results.map((r, k) => (
                  <li
                    key={r.breakdown ?? "$all"}
                    className="flex items-center justify-between gap-2"
                  >
                    <span className="flex min-w-0 items-center gap-1.5">
                      <span
                        aria-hidden
                        className="inline-block size-2 shrink-0 rounded-full"
                        style={{ background: colorAt(colors, k) }}
                      />
                      <span className="truncate" title={r.breakdown || t("insights.none_value")}>
                        {r.breakdown || t("insights.none_value")}
                      </span>
                    </span>
                    <span className="shrink-0 tabular-nums">
                      {fmtNumber(r.steps[i]?.count ?? 0)} · {fmtRatio(r.steps[i]?.conversion_rate)}
                    </span>
                  </li>
                ))}
              </ul>
            )}
            {!many && (
              <dl className="grid grid-cols-[minmax(0,1fr)_auto] gap-x-2 text-xs [&_dt]:truncate">
                <dt className="text-muted-foreground">{t("funnel.users")}</dt>
                <dd className="text-end tabular-nums">{fmtNumber(s.count)}</dd>
                <dt className="text-muted-foreground">{t("funnel.conversion")}</dt>
                <dd className="text-end tabular-nums">{fmtRatio(s.conversion_rate)}</dd>
                {i > 0 && (
                  <>
                    <dt className="text-muted-foreground">{t("funnel.from_previous")}</dt>
                    <dd className="text-end tabular-nums">{fmtRatio(s.step_conversion_rate)}</dd>
                    <dt className="text-muted-foreground">{t("funnel.dropped")}</dt>
                    <dd className="text-end tabular-nums">{fmtNumber(s.drop_off)}</dd>
                    <dt className="text-muted-foreground">{t("funnel.median_time")}</dt>
                    <dd className="text-end tabular-nums">
                      {fmtDuration(s.median_time_to_convert)}
                    </dd>
                  </>
                )}
              </dl>
            )}
          </li>
        ))}
      </PointMenu>
      {many && (
        <Legend
          labels={results.map((r) => r.breakdown ?? "")}
          colors={results.map((_, k) => colorAt(colors, k))}
        />
      )}
    </div>
  );
}
