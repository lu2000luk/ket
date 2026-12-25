// <BarList>: categorical values as labelled horizontal bars (a top list, funnel steps in a tile, a SQL result with a
// text x column). Bars are tinted with the first series color behind the label; the value is right-aligned with
// tabular figures, and an optional second value (a share, a conversion) sits before it. Plain HTML, so it scales to
// any tile width and reads well with a screen reader as a list.
import { fmtCompact, fmtNumber } from "./format";
import { PointMenu, pointIndex } from "./point-menu";

export interface BarRow {
  label: string;
  value: number | null;
  /** a second figure shown muted before the value (e.g. "34.3%") */
  note?: string;
}

export function BarList({
  rows,
  label,
  format = fmtCompact,
  max: maxIn,
}: {
  rows: BarRow[];
  label: string;
  format?: (n: number) => string;
  /** the value of a full bar (default: the largest value) */
  max?: number;
}) {
  const max = maxIn ?? Math.max(...rows.map((r) => r.value ?? 0), 0);
  return (
    <PointMenu
      render={<figure />}
      aria-label={label}
      className="m-0 flex min-w-0 flex-col gap-1"
      point={(at) => {
        const r = rows[pointIndex(at) ?? -1];
        return (
          r && {
            title: r.label,
            values: r.value == null ? [] : [{ label: r.label, text: fmtNumber(r.value) }],
          }
        );
      }}
    >
      <ul className="flex flex-col gap-1">
        {rows.map((r, i) => {
          const pct = max > 0 && r.value != null ? Math.max((r.value / max) * 100, 0.5) : 0;
          return (
            <li
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional (labels may repeat)
              key={i}
              data-point={i}
              className="relative flex h-8 min-w-0 items-center gap-3 overflow-hidden rounded-md px-2 text-body"
              title={r.value == null ? r.label : `${r.label}: ${fmtNumber(r.value)}`}
            >
              <span
                aria-hidden
                className="absolute inset-y-0 start-0 rounded-md bg-chart-1 opacity-20 dark:opacity-30"
                style={{ width: `${pct}%` }}
              />
              <span className="relative min-w-0 flex-1 truncate">{r.label}</span>
              {r.note && (
                <span className="relative shrink-0 text-meta text-muted-foreground tabular-nums">
                  {r.note}
                </span>
              )}
              <span className="relative w-14 shrink-0 text-end font-medium tabular-nums">
                {r.value == null ? "–" : format(r.value)}
              </span>
            </li>
          );
        })}
      </ul>
    </PointMenu>
  );
}
