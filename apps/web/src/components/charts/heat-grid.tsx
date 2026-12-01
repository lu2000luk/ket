// <HeatGrid>: a rows × columns matrix of values as tinted cells (a SQL table heatmap, the weekday × hour time heatmap
// of 15 §3.9). A real <table>, so it reads well with a screen reader and scales to any width; empty cells use
// --muted, values mix --chart-1 from 22 % to 100 % (in OKLab: no hue detour through red), so every theme gets its own ramp. Row totals sit on
// the right, column totals below; `columnTicks` thins the column headings (hours: 0, 6, 12, 18).
import { cn } from "@/lib/utils";
import { fmtCompact, fmtNumber } from "./format";

export function HeatGrid({
  rows,
  cols,
  values,
  label,
  format = fmtCompact,
  totals = true,
  columnTicks,
  summary,
}: {
  rows: string[];
  cols: string[];
  /** values[row][col] */
  values: (number | null)[][];
  label: string;
  format?: (n: number) => string;
  totals?: boolean;
  /** which column headings to show (default: all) */
  columnTicks?: (col: number) => boolean;
  /** one line under the grid ("Busiest on Mon around 16:00") */
  summary?: string;
}) {
  let lo = 0;
  let hi = 0;
  for (const r of values)
    for (const v of r)
      if (v != null) {
        lo = Math.min(lo, v);
        hi = Math.max(hi, v);
      }
  const span = hi - lo || 1;
  const share = (v: number) => 22 + ((v - lo) / span) * 78;
  const showValues = cols.length <= 12;
  const rowTotal = (r: number) => values[r].reduce<number>((a, v) => a + (v ?? 0), 0);
  const colTotal = (c: number) => values.reduce<number>((a, r) => a + (r[c] ?? 0), 0);
  return (
    <figure aria-label={label} className="m-0 flex min-w-0 flex-col gap-2">
      <div className="max-h-[28rem] overflow-auto">
        <table
          aria-label={label}
          className="w-full min-w-max table-fixed border-separate border-spacing-[3px] text-meta tabular-nums"
        >
          <thead>
            <tr>
              <th className="w-24" />
              {cols.map((c, i) => (
                <th
                  // biome-ignore lint/suspicious/noArrayIndexKey: columns are positional
                  key={i}
                  scope="col"
                  title={c}
                  className={cn(
                    "pb-1 text-center font-normal text-muted-foreground",
                    // thinned ticks may overhang their narrow cell; full headings truncate
                    columnTicks ? "whitespace-nowrap" : "truncate px-0.5",
                    showValues ? "min-w-14" : "min-w-3",
                  )}
                >
                  {!columnTicks || columnTicks(i) ? c : <span className="sr-only">{c}</span>}
                </th>
              ))}
              {totals && <th className="w-14" />}
            </tr>
          </thead>
          <tbody>
            {rows.map((r, ri) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional
              <tr key={ri}>
                <th
                  scope="row"
                  title={r}
                  className="max-w-24 truncate pe-2 text-start font-normal text-muted-foreground"
                >
                  {r}
                </th>
                {cols.map((c, ci) => {
                  const v = values[ri][ci];
                  const p = v == null || v === 0 ? 0 : share(v);
                  const text = `${r} · ${c}: ${v == null ? "–" : fmtNumber(v)}`;
                  return (
                    <td
                      // biome-ignore lint/suspicious/noArrayIndexKey: cells are positional
                      key={ci}
                      title={text}
                      aria-label={text}
                      className={cn(
                        "h-7 rounded-[3px] px-1 text-center",
                        p === 0 && "bg-muted",
                        p > 60 ? "text-white" : "text-foreground",
                      )}
                      style={
                        p
                          ? {
                              background: `color-mix(in oklab, var(--chart-1) ${p.toFixed(0)}%, var(--muted))`,
                            }
                          : undefined
                      }
                    >
                      {showValues && v != null && <span aria-hidden>{format(v)}</span>}
                    </td>
                  );
                })}
                {totals && (
                  <td className="ps-2 text-end text-muted-foreground">{format(rowTotal(ri))}</td>
                )}
              </tr>
            ))}
          </tbody>
          {totals && rows.length > 1 && (
            <tfoot>
              <tr>
                <th />
                {cols.map((c, ci) => (
                  <td
                    // biome-ignore lint/suspicious/noArrayIndexKey: columns are positional
                    key={ci}
                    className="pt-1 text-center text-muted-foreground"
                    title={`${c}: ${fmtNumber(colTotal(ci))}`}
                  >
                    {showValues ? format(colTotal(ci)) : null}
                  </td>
                ))}
                <td />
              </tr>
            </tfoot>
          )}
        </table>
      </div>
      {summary && <figcaption className="text-meta text-muted-foreground">{summary}</figcaption>}
    </figure>
  );
}

const WEEKDAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];

/** Values bucketed by weekday (Monday first) × hour of day in `timeZone` (undefined: the browser's). `times` are
 * epoch seconds; a null value counts 1 (rows). */
export function weekdayHour(
  times: number[],
  values: (number | null)[],
  timeZone?: string,
): number[][] {
  const grid = WEEKDAYS.map(() => Array<number>(24).fill(0));
  let f: Intl.DateTimeFormat;
  try {
    f = new Intl.DateTimeFormat("en-US", {
      timeZone,
      weekday: "short",
      hour: "numeric",
      hourCycle: "h23",
    });
  } catch {
    f = new Intl.DateTimeFormat("en-US", { weekday: "short", hour: "numeric", hourCycle: "h23" });
  }
  times.forEach((ts, i) => {
    const parts = f.formatToParts(new Date(ts * 1000));
    const d = WEEKDAYS.indexOf(parts.find((p) => p.type === "weekday")?.value ?? "");
    const h = Number(parts.find((p) => p.type === "hour")?.value) % 24;
    if (d >= 0 && h >= 0) grid[d][h] += values[i] ?? 1;
  });
  return grid;
}

/** Weekday names Monday first in `locale` (2024-01-01 was a Monday). */
export function weekdayNames(locale: string): string[] {
  const f = new Intl.DateTimeFormat(locale, { weekday: "short", timeZone: "UTC" });
  return WEEKDAYS.map((_, i) => f.format(new Date(Date.UTC(2024, 0, 1 + i))));
}

/** A calendar heatmap (weekday rows Monday first × week columns) of daily values; `times` are epoch seconds, days
 * without a value stay null. `weeks` holds each column's Monday as epoch seconds (UTC midnight of that day). */
export function calendarWeeks(
  times: number[],
  values: (number | null)[],
  timeZone?: string,
): { weeks: number[]; values: (number | null)[][] } {
  let f: Intl.DateTimeFormat;
  try {
    f = new Intl.DateTimeFormat("en-CA", {
      timeZone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    });
  } catch {
    f = new Intl.DateTimeFormat("en-CA", { year: "numeric", month: "2-digit", day: "2-digit" });
  }
  // each time's calendar day in the zone, as a UTC-midnight day number
  const days = times.map((ts) =>
    Math.floor(Date.parse(f.format(new Date(ts * 1000))) / 86_400_000),
  );
  if (days.length === 0) return { weeks: [], values: WEEKDAYS.map(() => []) };
  const monday = (d: number) => d - ((new Date(d * 86_400_000).getUTCDay() + 6) % 7);
  const first = monday(Math.min(...days));
  const n = Math.floor((monday(Math.max(...days)) - first) / 7) + 1;
  const grid: (number | null)[][] = WEEKDAYS.map(() => Array<number | null>(n).fill(null));
  days.forEach((d, i) => {
    const v = values[i];
    if (v == null || Number.isNaN(d)) return;
    const row = (new Date(d * 86_400_000).getUTCDay() + 6) % 7;
    const col = Math.floor((d - first) / 7);
    grid[row][col] = (grid[row][col] ?? 0) + v;
  });
  return { weeks: Array.from({ length: n }, (_, w) => (first + w * 7) * 86_400), values: grid };
}
