// <RetentionGrid> (08 §2.1): the cohort × period triangle as a real table, each cell shaded by its percentage
// (text always shows the number), periods not started yet blank, the running period marked, an average row.
// A cell is a button when `onSelect` is set (save that cohort's returning users as a cohort).

import { t } from "@/lib/i18n";
import type { RetentionAverage, RetentionCohort } from "@/lib/insights/types";
import { cn } from "@/lib/utils";
import { fmtBucket, fmtNumber, fmtPct } from "./format";
import { PointMenu, pointIndex } from "./point-menu";

const shade = (pct: number | null) =>
  pct == null
    ? undefined
    : `color-mix(in srgb, var(--chart-1) ${Math.round(Math.min(pct, 100) * 0.85)}%, transparent)`;

export function RetentionGrid({
  cohorts,
  average,
  interval,
  timeZone,
  label,
  describedBy,
  onSelect,
}: {
  cohorts: RetentionCohort[];
  average?: RetentionAverage;
  interval?: string;
  timeZone?: string;
  label: string;
  describedBy?: string;
  onSelect?: (cohort: RetentionCohort, period: number) => void;
}) {
  const cols = cohorts[0]?.data ?? [];
  const colLabel = (c: { from: number; to: number }) =>
    c.from === c.to
      ? t("retention.period", { n: c.from })
      : t("retention.periods", { from: c.from, to: c.to });
  return (
    <div className="max-h-[32rem] overflow-auto rounded-lg border">
      <table
        className="w-full border-collapse text-sm"
        aria-label={label}
        aria-describedby={describedBy}
      >
        <thead className="sticky top-0 bg-background">
          <tr>
            <th scope="col" className="p-2 text-start font-medium">
              {t("retention.cohort")}
            </th>
            <th scope="col" className="p-2 text-end font-medium">
              {t("retention.size")}
            </th>
            {cols.map((c) => (
              <th key={c.period} scope="col" className="p-2 text-end font-medium">
                {colLabel(c)}
              </th>
            ))}
          </tr>
        </thead>
        <PointMenu
          render={<tbody />}
          point={(at) => {
            const p = pointIndex(at);
            const co = p === null ? undefined : cohorts[Math.floor(p / cols.length)];
            const cell = co?.data[(p ?? 0) % cols.length];
            if (!co || !cell?.users) return null;
            const when = fmtBucket(co.ts, interval, timeZone);
            return {
              title: `${co.breakdown == null ? when : `${when} · ${co.breakdown}`} · ${colLabel(cell)}`,
              values: [
                { label: t("funnel.users"), text: fmtNumber(cell.users) },
                { label: "%", text: fmtPct(cell.pct) },
              ],
              onSelect: onSelect && (() => onSelect(co, cell.period)),
            };
          }}
        >
          {cohorts.map((co, r) => (
            <tr key={`${co.ts}-${co.breakdown}`} className="border-t">
              <th scope="row" className="whitespace-nowrap p-2 text-start font-normal">
                {fmtBucket(co.ts, interval, timeZone)}
                {co.breakdown != null && (
                  <span className="ms-1 text-muted-foreground">· {co.breakdown}</span>
                )}
              </th>
              <td className="p-2 text-end tabular-nums">{fmtNumber(co.size)}</td>
              {co.data.map((cell, c) => {
                const text = cell.users == null ? "" : fmtPct(cell.pct);
                const title =
                  cell.users == null ? undefined : `${fmtNumber(cell.users)} · ${fmtPct(cell.pct)}`;
                return (
                  <td
                    key={cell.period}
                    data-point={r * cols.length + c}
                    className={cn("p-0 text-end tabular-nums", cell.incomplete && "italic")}
                    style={{ background: shade(cell.pct) }}
                    title={title}
                  >
                    {onSelect && cell.users ? (
                      <button
                        type="button"
                        className="w-full p-2 text-end outline-none focus-visible:ring-2 focus-visible:ring-ring"
                        aria-label={t("retention.cell", {
                          cohort: fmtBucket(co.ts, interval, timeZone),
                          period: colLabel(cell),
                          users: fmtNumber(cell.users),
                          pct: fmtPct(cell.pct),
                        })}
                        onClick={() => onSelect(co, cell.period)}
                      >
                        {text}
                        {cell.incomplete && (
                          <span className="sr-only"> {t("retention.incomplete")}</span>
                        )}
                      </button>
                    ) : (
                      <span className="block p-2">{text}</span>
                    )}
                  </td>
                );
              })}
            </tr>
          ))}
        </PointMenu>
        {average && cohorts.length > 1 && (
          <tfoot>
            <tr className="border-t-2">
              <th scope="row" className="p-2 text-start font-medium">
                {t("retention.average")}
              </th>
              <td />
              {average.data.map((a) => (
                <td
                  key={a.period}
                  className="p-2 text-end font-medium tabular-nums"
                  style={{ background: shade(a.weighted_pct) }}
                  title={`${t("retention.mean")} ${fmtPct(a.pct)}`}
                >
                  {fmtPct(a.weighted_pct)}
                </td>
              ))}
            </tr>
          </tfoot>
        )}
      </table>
    </div>
  );
}
