// The builder's "Time heatmap" options (15 §3.10): grid, value (total or average per occurrence), time zone (project,
// viewer or a picked IANA zone), week start, colour scale, totals and summary switches, and up to 6 segments (name,
// filters, bots) with a "bots" preset, reordered by drag handle or arrow keys.
import { GripVertical, Plus, X } from "lucide-react";
import { useMemo } from "react";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { useReorder } from "@/components/widgets/reorder";
import { t } from "@/lib/i18n";
import { optKey } from "@/lib/insights/time-heatmap";
import type { HeatmapSegmentSpec, InsightQuery, TimeHeatmapOptions } from "@/lib/insights/types";
import { ChoiceField, SuggestField, TextField, ToggleRow } from "./fields";
import { FilterList } from "./filters";
import { Section } from "./options";
import type { Vocab } from "./vocab";

const AXES = ["weekday_hour", "monthday_hour", "date_hour", "calendar"] as const;
const AGGREGATES = ["sum", "average"] as const;
const WEEK_STARTS = ["locale", "monday", "sunday", "saturday"] as const;
const SCALES = ["sqrt", "linear", "log"] as const;
const BOTS = ["exclude", "include", "only"] as const;
export const MAX_SEGMENTS = 6;

const choices = <T extends string>(group: string, values: readonly T[]) =>
  values.map((value) => ({ value, label: t(optKey(group, value)) }));

function zones(): string[] {
  try {
    return (
      (Intl as { supportedValuesOf?: (k: string) => string[] }).supportedValuesOf?.("timeZone") ??
      []
    );
  } catch {
    return [];
  }
}

/** A segment key no other segment has (keys identify the toggle and the URL selection). */
function freshKey(segs: HeatmapSegmentSpec[], base: string) {
  const taken = new Set(segs.map((s) => s.key));
  if (!taken.has(base)) return base;
  let n = 2;
  while (taken.has(`${base}${n}`)) n++;
  return `${base}${n}`;
}

export function TimeHeatmapOptionsPanel({
  q,
  set,
  vocab,
}: {
  q: InsightQuery;
  set: (patch: Partial<InsightQuery>) => void;
  vocab: Vocab;
}) {
  const o: TimeHeatmapOptions = q.time_heatmap ?? {};
  const put = (patch: Partial<TimeHeatmapOptions>) => set({ time_heatmap: { ...o, ...patch } });
  const tz = o.timezone ?? "project";
  const tzMode = tz === "project" || tz === "viewer" ? tz : "zone";
  const allZones = useMemo(zones, []);
  return (
    <Section title={t("th.section")}>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("th.axes")}
          value={o.axes ?? "weekday_hour"}
          options={choices("axes", AXES)}
          onChange={(axes) => put({ axes })}
          className="w-48"
        />
        <ChoiceField
          label={t("th.aggregate")}
          value={o.aggregate ?? "sum"}
          options={choices("aggregate", AGGREGATES)}
          onChange={(aggregate) => put({ aggregate })}
          className="w-48"
        />
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("th.timezone")}
          value={tzMode}
          options={choices("timezone", ["project", "viewer", "zone"] as const)}
          onChange={(m) => put({ timezone: m === "zone" ? "UTC" : m })}
          className="w-36"
        />
        {tzMode === "zone" && (
          <SuggestField
            label={t("th.zone")}
            value={tz}
            items={allZones}
            placeholder="Europe/Rome"
            onChange={(timezone) => put({ timezone: timezone || "project" })}
            className="w-48"
          />
        )}
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("th.week_start")}
          value={o.week_start ?? "locale"}
          options={choices("week_start", WEEK_STARTS)}
          onChange={(week_start) => put({ week_start })}
          className="w-36"
        />
        <ChoiceField
          label={t("th.scale")}
          value={o.scale ?? "sqrt"}
          options={choices("scale", SCALES)}
          onChange={(scale) => put({ scale })}
          className="w-36"
        />
      </div>
      <div className="flex flex-wrap items-end gap-4">
        <ToggleRow label={t("th.marginals")}>
          <Switch
            aria-label={t("th.marginals")}
            checked={o.marginals ?? true}
            onCheckedChange={(v) => put({ marginals: v })}
          />
        </ToggleRow>
        <ToggleRow label={t("th.summary")}>
          <Switch
            aria-label={t("th.summary")}
            checked={o.summary ?? true}
            onCheckedChange={(v) => put({ summary: v })}
          />
        </ToggleRow>
      </div>
      <Segments value={o.segments ?? []} vocab={vocab} onChange={(segments) => put({ segments })} />
    </Section>
  );
}

function Segments({
  value,
  vocab,
  onChange,
}: {
  value: HeatmapSegmentSpec[];
  vocab: Vocab;
  onChange: (s: HeatmapSegmentSpec[]) => void;
}) {
  const reorder = useReorder(value, onChange);
  const setAt = (i: number, s: HeatmapSegmentSpec) =>
    onChange(value.map((x, j) => (j === i ? s : x)));
  const full = value.length >= MAX_SEGMENTS;
  const hasBots = value.some((s) => s.bots === "only");
  const addBots = () => {
    // the preset is "All traffic | Bots": a lone bots segment would hide the rest of the traffic
    const base = value.length
      ? value
      : [{ key: "all", label: t("th.all_traffic") } as HeatmapSegmentSpec];
    onChange([...base, { key: freshKey(base, "bots"), label: t("th.bots"), bots: "only" }]);
  };
  return (
    <div className="flex flex-col gap-2">
      <span className="text-muted-foreground text-xs">{t("th.segments")}</span>
      {value.length > 0 && (
        <ol className="flex flex-col gap-2" data-reorder="">
          {value.map((s, i) => {
            const name = s.label || t("th.segment_n", { n: i + 1 });
            return (
              <li
                key={s.key}
                {...reorder.item(i)}
                className="flex flex-col gap-2 rounded-lg border p-2 data-dragging:opacity-50 data-over:border-t-brand"
              >
                <div className="flex items-end gap-2">
                  <button
                    type="button"
                    {...reorder.handle(i)}
                    aria-label={t("th.move_segment", { name })}
                    className="flex h-8 w-5 shrink-0 cursor-grab items-center justify-center rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
                  >
                    <GripVertical className="size-4" aria-hidden />
                  </button>
                  <TextField
                    label={t("th.segment_name", { name })}
                    value={s.label ?? ""}
                    placeholder={t("th.segment_n", { n: i + 1 })}
                    onChange={(label) => setAt(i, { ...s, label })}
                    className="min-w-28 flex-1"
                  />
                  <ChoiceField
                    label={t("th.bots")}
                    value={s.bots ?? "exclude"}
                    options={choices("bots", BOTS)}
                    onChange={(bots) => setAt(i, { ...s, bots })}
                    className="w-32"
                  />
                  <Button
                    variant="ghost"
                    size="icon-sm"
                    aria-label={t("th.remove_segment", { name })}
                    onClick={() => onChange(value.filter((_, j) => j !== i))}
                  >
                    <X aria-hidden />
                  </Button>
                </div>
                <FilterList
                  label={t("th.segment_filters", { name })}
                  filters={s.filters}
                  vocab={vocab}
                  onChange={(filters) => setAt(i, { ...s, filters })}
                />
              </li>
            );
          })}
        </ol>
      )}
      {reorder.status}
      <div className="flex flex-wrap gap-2">
        <Button
          variant="outline"
          size="sm"
          disabled={full}
          onClick={() =>
            onChange([
              ...value,
              { key: freshKey(value, `s${value.length + 1}`), label: "", bots: "exclude" },
            ])
          }
        >
          <Plus aria-hidden />
          {t("th.add_segment")}
        </Button>
        {!hasBots && (
          <Button variant="outline" size="sm" disabled={full} onClick={addBots}>
            <Plus aria-hidden />
            {t("th.add_bots")}
          </Button>
        )}
      </div>
    </div>
  );
}
