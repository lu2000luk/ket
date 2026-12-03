// Series (trends, stickiness, lifecycle, retention) and steps (funnels) of an insight: event, math and its property,
// a label and per-series filters. Steps can be reordered; letters (A, B, …) are what formulas refer to.
import { ArrowDown, ArrowUp, Plus, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { type MessageKey, t } from "@/lib/i18n";
import { MATHS, TH_MATHS, takesProp } from "@/lib/insights/ast";
import type { InsightKind, InsightSeries } from "@/lib/insights/types";
import { ChoiceField, SuggestField, TextField } from "./fields";
import { FilterList } from "./filters";
import type { Vocab } from "./vocab";

export const letter = (i: number) => String.fromCharCode(65 + (i % 26));

/** How many series a kind takes: [min, max]. */
export function seriesBounds(kind: InsightKind): [number, number] {
  if (kind === "lifecycle" || kind === "time_heatmap") return [1, 1];
  if (kind === "retention") return [1, 2];
  if (kind === "funnel" || kind === "funnel_correlation" || kind === "paths") return [2, 20];
  return [1, 20];
}

function rowTitle(kind: InsightKind, i: number) {
  if (kind === "funnel" || kind === "funnel_correlation" || kind === "paths")
    return t("series.step", { n: i + 1 });
  if (kind === "retention") return t(i === 0 ? "series.start_event" : "series.return_event");
  return t("series.series", { letter: letter(i) });
}

export function SeriesEditor({
  kind,
  series,
  vocab,
  onChange,
}: {
  kind: InsightKind;
  series: InsightSeries[];
  vocab: Vocab;
  onChange: (s: InsightSeries[]) => void;
}) {
  const [, max] = seriesBounds(kind);
  const steps = kind === "funnel" || kind === "funnel_correlation" || kind === "paths";
  const heat = kind === "time_heatmap";
  const withMath = kind === "trends" || heat;
  // a time heatmap reads every event with `$any` (15 §3.10: offered first)
  const events = heat ? ["$any", ...vocab.events.filter((e) => e !== "$any")] : vocab.events;
  const maths = heat ? MATHS.filter((m) => TH_MATHS.has(m)) : MATHS;
  const set = (i: number, s: InsightSeries) => onChange(series.map((x, j) => (j === i ? s : x)));
  const swap = (i: number, j: number) => {
    const next = [...series];
    [next[i], next[j]] = [next[j], next[i]];
    onChange(next);
  };
  return (
    <div className="flex flex-col gap-2">
      <ol className="flex flex-col gap-2">
        {series.map((s, i) => {
          const title = rowTitle(kind, i);
          return (
            // series have no ids; their position is what formulas and steps mean
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <li key={i} className="flex flex-col gap-2 rounded-lg border p-2">
              <div className="flex items-center justify-between gap-2">
                <span className="font-medium text-sm">{title}</span>
                <div className="flex gap-1">
                  {steps && (
                    <>
                      <Button
                        variant="ghost"
                        size="icon-xs"
                        disabled={i === 0}
                        aria-label={t("series.move_up", { name: title })}
                        onClick={() => swap(i, i - 1)}
                      >
                        <ArrowUp aria-hidden />
                      </Button>
                      <Button
                        variant="ghost"
                        size="icon-xs"
                        disabled={i === series.length - 1}
                        aria-label={t("series.move_down", { name: title })}
                        onClick={() => swap(i, i + 1)}
                      >
                        <ArrowDown aria-hidden />
                      </Button>
                    </>
                  )}
                  {series.length > 1 && (
                    <Button
                      variant="ghost"
                      size="icon-xs"
                      aria-label={t("series.remove", { name: title })}
                      onClick={() => onChange(series.filter((_, j) => j !== i))}
                    >
                      <X aria-hidden />
                    </Button>
                  )}
                </div>
              </div>
              <div className="flex flex-wrap items-end gap-2">
                <SuggestField
                  label={t("series.event", { name: title })}
                  value={s.event}
                  items={events}
                  icons={vocab.eventIcons}
                  itemLabel={
                    heat ? (e) => (e === "$any" ? t("th.any_event") : undefined) : undefined
                  }
                  placeholder="$pageview"
                  onChange={(event) => set(i, { ...s, event })}
                  className="min-w-40 flex-1"
                />
                {withMath && (
                  <ChoiceField
                    label={t("series.math", { name: title })}
                    value={s.math ?? "total"}
                    options={maths.map((m) => ({ value: m, label: t(`math.${m}` as MessageKey) }))}
                    onChange={(math) =>
                      set(i, { ...s, math, ...(takesProp(math) ? {} : { prop: undefined }) })
                    }
                    className="w-44"
                  />
                )}
                {withMath && takesProp(s.math) && (
                  <SuggestField
                    label={t("series.prop", { name: title })}
                    value={s.prop ?? ""}
                    items={vocab.props}
                    onChange={(prop) => set(i, { ...s, prop })}
                    className="w-40"
                  />
                )}
                <TextField
                  label={t("series.label", { name: title })}
                  value={s.label ?? ""}
                  placeholder={s.event}
                  onChange={(label) => set(i, { ...s, label })}
                  className="w-36"
                />
              </div>
              <FilterList
                label={t("series.filters", { name: title })}
                filters={s.filters}
                vocab={vocab}
                onChange={(filters) => set(i, { ...s, filters })}
              />
            </li>
          );
        })}
      </ol>
      {series.length < max && (
        <Button
          variant="outline"
          size="sm"
          className="self-start"
          onClick={() =>
            onChange([...series, { event: "", ...(withMath ? { math: "total" } : {}) }])
          }
        >
          <Plus aria-hidden />
          {t(steps ? "series.add_step" : "series.add")}
        </Button>
      )}
    </div>
  );
}
