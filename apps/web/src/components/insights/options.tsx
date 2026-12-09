// The builder's option panels: range, interval, comparison, breakdown and filters every kind shares, then each
// kind's own options (02 §10.3 "Options beyond the examples"). Every field edits the AST directly.
import { Plus, X } from "lucide-react";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Switch } from "@/components/ui/switch";
import { type MessageKey, t } from "@/lib/i18n";
import {
  DATE_PRESETS,
  INTERVALS,
  takesBreakdown,
  takesCompare,
  takesInterval,
} from "@/lib/insights/ast";
import type {
  CorrelationOptions,
  DateRange,
  FunnelOptions,
  InsightQuery,
  Interval,
  PathPoint,
  PathsOptions,
  RetentionOptions,
} from "@/lib/insights/types";
import { ChoiceField, Labelled, NumberField, SuggestField, TextField, ToggleRow } from "./fields";
import { FilterList } from "./filters";
import { sourceLabel, type Vocab } from "./vocab";

type Patch = (patch: Partial<InsightQuery>) => void;

/** One group of the builder's settings panel: a title and its controls, hairlines between groups. */
export function Section({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <section className="flex flex-col gap-3 border-t p-4 first:border-t-0" aria-label={title}>
      <h3 className="text-section">{title}</h3>
      {children}
    </section>
  );
}

const list = (s: string) =>
  s
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);
const ints = (s: string) =>
  list(s)
    .map(Number)
    .filter((n) => Number.isInteger(n) && n > 0);

export function DateRangeField({
  value,
  onChange,
}: {
  value: DateRange;
  onChange: (r: DateRange) => void;
}) {
  const isPreset = !value.to && (DATE_PRESETS as readonly string[]).includes(value.from);
  const [custom, setCustom] = useState(!isPreset);
  const preset = custom || !isPreset ? "custom" : value.from;
  return (
    <div className="flex flex-wrap items-end gap-2">
      <ChoiceField
        label={t("range.label")}
        value={preset}
        options={[
          ...DATE_PRESETS.map((p) => ({
            value: p as string,
            label: t(`range.${p}` as MessageKey),
          })),
          { value: "custom", label: t("range.custom") },
        ]}
        onChange={(p) => {
          setCustom(p === "custom");
          if (p !== "custom") onChange({ from: p, timezone: value.timezone });
        }}
        className="w-40"
      />
      {preset === "custom" && (
        <>
          <TextField
            label={t("range.from")}
            value={value.from}
            placeholder="-30d, 2026-03-01"
            onChange={(from) => onChange({ ...value, from })}
            className="w-36"
          />
          <TextField
            label={t("range.to")}
            value={value.to ?? ""}
            placeholder={t("range.now")}
            onChange={(to) => onChange({ ...value, to: to || null })}
            className="w-36"
          />
        </>
      )}
      <TextField
        label={t("range.timezone")}
        value={value.timezone ?? ""}
        placeholder={t("range.timezone_default")}
        onChange={(timezone) => onChange({ ...value, timezone: timezone || null })}
        className="w-40"
      />
    </div>
  );
}

const COMPARE = ["none", "previous_period", "-7d", "-4w", "-1M", "-1y"] as const;

export function CommonOptions({
  q,
  set,
  vocab,
  sources = [],
}: {
  q: InsightQuery;
  set: Patch;
  vocab: Vocab;
  /** the env's event-import sources (`useImportSources`); the Source picker shows only with one */
  sources?: string[];
}) {
  const compare = q.compare_to ?? q.compare ?? "none";
  const bd = q.breakdown;
  return (
    <>
      <Section title={t("insights.section.range")}>
        <DateRangeField value={q.date_range} onChange={(date_range) => set({ date_range })} />
        <div className="flex flex-wrap items-end gap-2">
          {takesInterval(q.kind) && (
            <ChoiceField
              label={t("insights.interval")}
              value={q.interval ?? "auto"}
              options={[
                { value: "auto", label: t("interval.auto") },
                ...INTERVALS.map((i) => ({
                  value: i as string,
                  label: t(`interval.${i}` as MessageKey),
                })),
              ]}
              onChange={(v) => set({ interval: v === "auto" ? undefined : (v as Interval) })}
              className="w-32"
            />
          )}
          {takesCompare(q.kind) && (
            <ChoiceField
              label={t("insights.compare")}
              value={compare}
              options={COMPARE.map((c) => ({
                value: c as string,
                label: t(`compare.${c}` as MessageKey),
              }))}
              onChange={(c) =>
                set(
                  c === "none"
                    ? { compare: undefined, compare_to: undefined }
                    : c === "previous_period"
                      ? { compare: "previous_period", compare_to: undefined }
                      : { compare: undefined, compare_to: c },
                )
              }
              className="w-44"
            />
          )}
        </div>
      </Section>
      {takesBreakdown(q.kind) && (
        <Section title={t("insights.section.breakdown")}>
          <div className="flex flex-wrap items-end gap-2">
            <ChoiceField
              label={t("breakdown.scope")}
              value={bd?.scope ?? "event"}
              options={(["event", "user", "group"] as const).map((s) => ({
                value: s,
                label: t(`filter.scope.${s}` as MessageKey),
              }))}
              onChange={(scope) => set({ breakdown: { prop: bd?.prop ?? "", ...bd, scope } })}
              className="w-28"
            />
            {bd?.scope === "group" && (
              <SuggestField
                label={t("filter.group_type")}
                value={bd.group_type ?? ""}
                items={vocab.groupTypes}
                onChange={(group_type) => set({ breakdown: { ...bd, group_type } })}
                className="w-32"
              />
            )}
            <SuggestField
              label={t("breakdown.prop")}
              value={bd?.prop ?? ""}
              items={vocab.props}
              placeholder={t("breakdown.none")}
              onChange={(prop) => set({ breakdown: { scope: bd?.scope ?? "event", ...bd, prop } })}
              className="w-44"
            />
            <NumberField
              label={t("breakdown.limit")}
              placeholder={t("insights.auto")}
              value={bd?.limit}
              min={1}
              max={100}
              onChange={(limit) => bd && set({ breakdown: { ...bd, limit } })}
              className="w-24"
            />
          </div>
        </Section>
      )}
      <Section title={t("insights.section.filters")}>
        <FilterList
          label={t("insights.filters")}
          filters={q.filters}
          vocab={vocab}
          onChange={(filters) => set({ filters })}
        />
        <div className="flex flex-wrap items-end gap-4">
          <ToggleRow label={t("insights.exclude_bots")}>
            <Switch
              aria-label={t("insights.exclude_bots")}
              checked={q.exclude_bots ?? true}
              onCheckedChange={(v) => set({ exclude_bots: v })}
            />
          </ToggleRow>
          <ToggleRow label={t("insights.auto_sampling")}>
            <Switch
              aria-label={t("insights.auto_sampling")}
              checked={q.auto_sampling ?? true}
              onCheckedChange={(v) => set({ auto_sampling: v ? undefined : false })}
            />
          </ToggleRow>
          <NumberField
            label={t("insights.sampling")}
            placeholder="1.0"
            value={q.sampling}
            min={0.01}
            max={0.99}
            step={0.01}
            onChange={(sampling) => set({ sampling })}
            className="w-28"
          />
          {(sources.length > 0 || q.source) && (
            <ChoiceField
              label={t("insights.source")}
              value={q.source ?? "default"}
              options={[
                { value: "default", label: t("insights.source_default") },
                ...[...new Set(["sdk", "all", ...sources, ...(q.source ? [q.source] : [])])].map(
                  (s) => ({ value: s, label: sourceLabel(s) }),
                ),
              ]}
              onChange={(v) => set({ source: v === "default" ? undefined : v })}
              className="w-44"
            />
          )}
          {q.kind !== "paths" && vocab.groupTypes.length > 0 && (
            <ChoiceField
              label={t("insights.aggregation")}
              value={q.aggregation_group_type ?? "$users"}
              options={[
                { value: "$users", label: t("insights.aggregation_users") },
                ...vocab.groupTypes.map((g) => ({ value: g, label: g })),
              ]}
              onChange={(g) => set({ aggregation_group_type: g === "$users" ? undefined : g })}
              className="w-36"
            />
          )}
        </div>
      </Section>
    </>
  );
}

export function TrendsOptions({ q, set }: { q: InsightQuery; set: Patch }) {
  return (
    <Section title={t("insights.section.display")}>
      <div className="flex flex-wrap items-end gap-2">
        <TextField
          label={t("trends.formula")}
          value={q.formula ?? ""}
          placeholder="A / B"
          onChange={(formula) => set({ formula })}
          className="w-40"
        />
        <ChoiceField
          label={t("trends.display")}
          value={q.trends?.display ?? "linear"}
          options={[
            { value: "linear", label: t("trends.linear") },
            { value: "cumulative", label: t("trends.cumulative") },
          ]}
          onChange={(display) => set({ trends: { ...q.trends, display } })}
          className="w-36"
        />
        <NumberField
          label={t("trends.smoothing")}
          placeholder="1"
          value={q.trends?.smoothing}
          min={1}
          max={30}
          onChange={(smoothing) => set({ trends: { ...q.trends, smoothing } })}
          className="w-28"
        />
      </div>
    </Section>
  );
}

const UNITS = ["minute", "hour", "day", "week", "month", "year"] as const;

export function FunnelOptionsPanel({
  q,
  set,
  vocab,
}: {
  q: InsightQuery;
  set: Patch;
  vocab: Vocab;
}) {
  const f: FunnelOptions = q.funnel ?? {};
  const put = (patch: Partial<FunnelOptions>) => set({ funnel: { ...f, ...patch } });
  const steps = (q.series ?? []).length;
  const viz = f.viz ?? "steps";
  return (
    <Section title={t("insights.section.funnel")}>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("funnel.order")}
          value={f.order ?? "ordered"}
          options={(["ordered", "strict", "unordered"] as const).map((o) => ({
            value: o,
            label: t(`funnel.order.${o}` as MessageKey),
          }))}
          onChange={(order) => put({ order })}
          className="w-32"
        />
        <NumberField
          label={t("funnel.window")}
          value={f.window?.value}
          min={1}
          onChange={(value) =>
            put({ window: value ? { unit: f.window?.unit ?? "day", value } : null })
          }
          className="w-24"
        />
        <ChoiceField
          label={t("funnel.window_unit")}
          value={f.window?.unit ?? "day"}
          options={UNITS.map((u) => ({ value: u, label: t(`interval.${u}` as MessageKey) }))}
          onChange={(unit) => put({ window: { value: f.window?.value ?? 14, unit } })}
          className="w-28"
        />
        {q.kind === "funnel" && (
          <ChoiceField
            label={t("funnel.viz")}
            value={viz}
            options={(["steps", "time_to_convert", "trends"] as const).map((v) => ({
              value: v,
              label: t(`funnel.viz.${v}` as MessageKey),
            }))}
            onChange={(v) => put({ viz: v })}
            className="w-40"
          />
        )}
      </div>
      {q.kind === "funnel" && viz !== "steps" && (
        <div className="flex flex-wrap items-end gap-2">
          <NumberField
            label={t("funnel.from_step")}
            value={f.from_step == null ? undefined : f.from_step + 1}
            min={1}
            max={steps}
            onChange={(n) => put({ from_step: n == null ? undefined : n - 1 })}
            className="w-24"
          />
          <NumberField
            label={t("funnel.to_step")}
            value={f.to_step == null ? undefined : f.to_step + 1}
            min={2}
            max={steps}
            onChange={(n) => put({ to_step: n == null ? undefined : n - 1 })}
            className="w-24"
          />
          {viz === "time_to_convert" && (
            <>
              <NumberField
                label={t("funnel.bins")}
                value={f.bins}
                min={1}
                max={100}
                onChange={(bins) => put({ bins })}
                className="w-24"
              />
              <NumberField
                label={t("funnel.bin_seconds")}
                value={f.bin_seconds}
                min={1}
                onChange={(bin_seconds) => put({ bin_seconds })}
                className="w-28"
              />
            </>
          )}
        </div>
      )}
      {q.breakdown?.prop && (
        <div className="flex flex-wrap items-end gap-2">
          <ChoiceField
            label={t("funnel.attribution")}
            value={f.breakdown_attribution ?? "first_touch"}
            options={(["first_touch", "last_touch", "step"] as const).map((a) => ({
              value: a,
              label: t(`funnel.attribution.${a}` as MessageKey),
            }))}
            onChange={(breakdown_attribution) => put({ breakdown_attribution })}
            className="w-40"
          />
          {f.breakdown_attribution === "step" && (
            <NumberField
              label={t("funnel.attribution_step")}
              value={f.attribution_step == null ? undefined : f.attribution_step + 1}
              min={1}
              max={steps}
              onChange={(n) => put({ attribution_step: n == null ? undefined : n - 1 })}
              className="w-24"
            />
          )}
        </div>
      )}
      <Labelled label={t("funnel.exclusions")}>
        <ul className="flex flex-col gap-2">
          {(f.exclusions ?? []).map((x, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <li key={i} className="flex flex-wrap items-end gap-2">
              <SuggestField
                label={t("funnel.exclusion_event", { n: i + 1 })}
                value={x.event}
                items={vocab.events}
                icons={vocab.eventIcons}
                onChange={(event) =>
                  put({
                    exclusions: (f.exclusions ?? []).map((e, j) => (j === i ? { ...e, event } : e)),
                  })
                }
                className="w-44"
              />
              <NumberField
                label={t("funnel.exclusion_from", { n: i + 1 })}
                value={x.from_step == null ? undefined : x.from_step + 1}
                min={1}
                onChange={(n) =>
                  put({
                    exclusions: (f.exclusions ?? []).map((e, j) =>
                      j === i ? { ...e, from_step: n == null ? undefined : n - 1 } : e,
                    ),
                  })
                }
                className="w-24"
              />
              <NumberField
                label={t("funnel.exclusion_to", { n: i + 1 })}
                value={x.to_step == null ? undefined : x.to_step + 1}
                min={2}
                onChange={(n) =>
                  put({
                    exclusions: (f.exclusions ?? []).map((e, j) =>
                      j === i ? { ...e, to_step: n == null ? undefined : n - 1 } : e,
                    ),
                  })
                }
                className="w-24"
              />
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("funnel.exclusion_remove", { n: i + 1 })}
                onClick={() => put({ exclusions: (f.exclusions ?? []).filter((_, j) => j !== i) })}
              >
                <X aria-hidden />
              </Button>
            </li>
          ))}
        </ul>
        <Button
          variant="outline"
          size="xs"
          className="self-start"
          onClick={() => put({ exclusions: [...(f.exclusions ?? []), { event: "" }] })}
        >
          <Plus aria-hidden />
          {t("funnel.exclusion_add")}
        </Button>
      </Labelled>
    </Section>
  );
}

export function RetentionOptionsPanel({ q, set }: { q: InsightQuery; set: Patch }) {
  const r: RetentionOptions = q.retention ?? {};
  const put = (patch: Partial<RetentionOptions>) => set({ retention: { ...r, ...patch } });
  return (
    <Section title={t("insights.section.retention")}>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("retention.type")}
          value={r.type ?? "first_time"}
          options={(["first_time", "recurring"] as const).map((v) => ({
            value: v,
            label: t(`retention.type.${v}` as MessageKey),
          }))}
          onChange={(type) => put({ type })}
          className="w-36"
        />
        <NumberField
          label={t("retention.periods_label")}
          value={r.periods}
          min={1}
          max={100}
          onChange={(periods) => put({ periods })}
          className="w-24"
        />
        <TextField
          label={t("retention.brackets")}
          value={(r.brackets ?? []).join(", ")}
          placeholder="1, 2, 4"
          onChange={(s) => put({ brackets: ints(s) })}
          className="w-32"
        />
        <ToggleRow label={t("retention.cumulative")}>
          <Switch
            aria-label={t("retention.cumulative")}
            checked={!!r.cumulative}
            onCheckedChange={(v) => put({ cumulative: v })}
          />
        </ToggleRow>
      </div>
    </Section>
  );
}

const POINT_TYPES = ["event", "page", "screen"] as const;

function PointField({
  label,
  value,
  onChange,
  vocab,
}: {
  label: string;
  value: PathPoint | null | undefined;
  onChange: (p: PathPoint | null) => void;
  vocab: Vocab;
}) {
  return (
    <div className="flex items-end gap-1">
      <ChoiceField
        label={t("paths.point_type", { what: label })}
        value={value?.type ?? "page"}
        options={POINT_TYPES.map((p) => ({ value: p, label: t(`paths.type.${p}` as MessageKey) }))}
        onChange={(type) => onChange({ type, name: value?.name ?? "" })}
        className="w-28"
      />
      <SuggestField
        label={label}
        value={value?.name ?? ""}
        items={value?.type === "event" ? vocab.events : []}
        icons={value?.type === "event" ? vocab.eventIcons : undefined}
        placeholder={t("paths.any")}
        onChange={(name) => onChange(name ? { type: value?.type ?? "page", name } : null)}
        className="w-44"
      />
    </div>
  );
}

export function PathsOptionsPanel({
  q,
  set,
  vocab,
}: {
  q: InsightQuery;
  set: Patch;
  vocab: Vocab;
}) {
  const p: PathsOptions = q.paths ?? {};
  const put = (patch: Partial<PathsOptions>) => set({ paths: { ...p, ...patch } });
  const types = p.types ?? [...POINT_TYPES];
  return (
    <Section title={t("insights.section.paths")}>
      <fieldset className="flex flex-wrap gap-4">
        <legend className="sr-only">{t("paths.types")}</legend>
        {POINT_TYPES.map((ty) => (
          <ToggleRow key={ty} label={t(`paths.type.${ty}` as MessageKey)}>
            <Checkbox
              aria-label={t(`paths.type.${ty}` as MessageKey)}
              checked={types.includes(ty)}
              onCheckedChange={(v) => {
                const next = v ? [...types, ty] : types.filter((x) => x !== ty);
                if (next.length) put({ types: next.length === 3 ? undefined : next });
              }}
            />
          </ToggleRow>
        ))}
      </fieldset>
      <div className="flex flex-wrap items-end gap-2">
        <PointField
          label={t("paths.start")}
          value={p.start}
          vocab={vocab}
          onChange={(start) => put({ start })}
        />
        <PointField
          label={t("paths.end")}
          value={p.end}
          vocab={vocab}
          onChange={(end) => put({ end })}
        />
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <NumberField
          label={t("paths.steps")}
          value={p.steps}
          min={2}
          max={20}
          onChange={(steps) => put({ steps })}
          className="w-24"
        />
        <NumberField
          label={t("paths.edge_limit")}
          value={p.edge_limit}
          min={1}
          max={50}
          onChange={(edge_limit) => put({ edge_limit })}
          className="w-24"
        />
        <ChoiceField
          label={t("paths.per")}
          value={p.per ?? "session"}
          options={(["session", "user"] as const).map((v) => ({
            value: v,
            label: t(`paths.per.${v}` as MessageKey),
          }))}
          onChange={(per) => put({ per })}
          className="w-32"
        />
        <NumberField
          label={t("paths.min_edge")}
          value={p.min_edge_weight}
          min={1}
          onChange={(min_edge_weight) => put({ min_edge_weight })}
          className="w-28"
        />
        <NumberField
          label={t("paths.max_edge")}
          value={p.max_edge_weight}
          min={1}
          onChange={(max_edge_weight) => put({ max_edge_weight })}
          className="w-28"
        />
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <NumberField
          label={t("paths.window")}
          value={p.window?.value}
          min={1}
          onChange={(value) =>
            put({ window: value ? { unit: p.window?.unit ?? "hour", value } : null })
          }
          className="w-24"
        />
        <ChoiceField
          label={t("paths.window_unit")}
          value={p.window?.unit ?? "hour"}
          options={(["minute", "hour", "day", "week"] as const).map((u) => ({
            value: u,
            label: t(`interval.${u}` as MessageKey),
          }))}
          onChange={(unit) => put({ window: { value: p.window?.value ?? 1, unit } })}
          className="w-28"
        />
        <TextField
          label={t("paths.groupings")}
          value={(p.groupings ?? []).join(", ")}
          placeholder="/product/*"
          onChange={(s) => put({ groupings: list(s) })}
          className="w-56"
        />
      </div>
      <Labelled label={t("paths.cleaning")}>
        <ul className="flex flex-col gap-2">
          {(p.cleaning ?? []).map((c, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <li key={i} className="flex flex-wrap items-end gap-2">
              <TextField
                label={t("paths.regex", { n: i + 1 })}
                value={c.regex}
                placeholder="/user/\\d+"
                onChange={(regex) =>
                  put({
                    cleaning: (p.cleaning ?? []).map((x, j) => (j === i ? { ...x, regex } : x)),
                  })
                }
                className="w-48"
              />
              <TextField
                label={t("paths.alias", { n: i + 1 })}
                value={c.alias}
                placeholder="/user/:id"
                onChange={(alias) =>
                  put({
                    cleaning: (p.cleaning ?? []).map((x, j) => (j === i ? { ...x, alias } : x)),
                  })
                }
                className="w-40"
              />
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("paths.cleaning_remove", { n: i + 1 })}
                onClick={() => put({ cleaning: (p.cleaning ?? []).filter((_, j) => j !== i) })}
              >
                <X aria-hidden />
              </Button>
            </li>
          ))}
        </ul>
        <Button
          variant="outline"
          size="xs"
          className="self-start"
          onClick={() => put({ cleaning: [...(p.cleaning ?? []), { regex: "", alias: "" }] })}
        >
          <Plus aria-hidden />
          {t("paths.cleaning_add")}
        </Button>
      </Labelled>
      <Labelled label={t("paths.exclude")}>
        <ul className="flex flex-col gap-2">
          {(p.exclude ?? []).map((x, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <li key={i} className="flex items-end gap-2">
              <PointField
                label={t("paths.exclude_n", { n: i + 1 })}
                value={x}
                vocab={vocab}
                onChange={(pt) =>
                  put({
                    exclude: (p.exclude ?? []).map((e, j) =>
                      j === i ? (pt ?? { type: e.type, name: "" }) : e,
                    ),
                  })
                }
              />
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("paths.exclude_remove", { n: i + 1 })}
                onClick={() => put({ exclude: (p.exclude ?? []).filter((_, j) => j !== i) })}
              >
                <X aria-hidden />
              </Button>
            </li>
          ))}
        </ul>
        <Button
          variant="outline"
          size="xs"
          className="self-start"
          onClick={() => put({ exclude: [...(p.exclude ?? []), { type: "page", name: "" }] })}
        >
          <Plus aria-hidden />
          {t("paths.exclude_add")}
        </Button>
      </Labelled>
      <div className="flex flex-wrap items-end gap-2">
        <NumberField
          label={t("paths.funnel_step")}
          value={p.funnel_step}
          min={1}
          onChange={(funnel_step) =>
            set({
              paths: { ...p, funnel_step },
              ...(funnel_step && !q.series?.length
                ? {
                    series: [{ event: "" }, { event: "" }],
                    funnel: { order: "ordered", window: { value: 14, unit: "day" } },
                  }
                : {}),
            })
          }
          className="w-28"
        />
        {p.funnel_step != null && (
          <ChoiceField
            label={t("paths.funnel_mode")}
            value={p.funnel_mode ?? "between"}
            options={(["between", "dropoff", "after", "before"] as const).map((m) => ({
              value: m,
              label: t(`paths.funnel_mode.${m}` as MessageKey),
            }))}
            onChange={(funnel_mode) => put({ funnel_mode })}
            className="w-36"
          />
        )}
      </div>
    </Section>
  );
}

export function CorrelationOptionsPanel({
  q,
  set,
  vocab,
}: {
  q: InsightQuery;
  set: Patch;
  vocab: Vocab;
}) {
  const c: CorrelationOptions = q.correlation ?? {};
  const put = (patch: Partial<CorrelationOptions>) => set({ correlation: { ...c, ...patch } });
  const steps = (q.series ?? []).length;
  return (
    <Section title={t("insights.section.correlation")}>
      <div className="flex flex-wrap items-end gap-2">
        <ChoiceField
          label={t("correlation.type")}
          value={c.type ?? "events"}
          options={(["events", "properties", "user_properties"] as const).map((v) => ({
            value: v,
            label: t(`correlation.type.${v}` as MessageKey),
          }))}
          onChange={(type) => put({ type })}
          className="w-40"
        />
        <NumberField
          label={t("correlation.target_step")}
          value={c.target_step == null ? undefined : c.target_step + 1}
          min={2}
          max={steps}
          onChange={(n) => put({ target_step: n == null ? undefined : n - 1 })}
          className="w-28"
        />
        <NumberField
          label={t("correlation.min_users")}
          value={c.min_users}
          min={1}
          onChange={(min_users) => put({ min_users })}
          className="w-24"
        />
        <NumberField
          label={t("correlation.limit")}
          value={c.limit}
          min={1}
          max={100}
          onChange={(limit) => put({ limit })}
          className="w-24"
        />
        <NumberField
          label={t("correlation.max_p")}
          value={c.max_p_value}
          min={0}
          max={1}
          step={0.01}
          onChange={(max_p_value) => put({ max_p_value })}
          className="w-28"
        />
        {c.type === "user_properties" && (
          <NumberField
            label={t("correlation.max_props")}
            value={c.max_props}
            min={1}
            max={200}
            onChange={(max_props) => put({ max_props })}
            className="w-28"
          />
        )}
      </div>
      {c.type === "properties" && (
        <Labelled label={t("correlation.props")}>
          <ul className="flex flex-col gap-2">
            {(c.props ?? []).map((pr, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
              <li key={i} className="flex items-end gap-2">
                <ChoiceField
                  label={t("correlation.prop_scope", { n: i + 1 })}
                  value={pr.scope}
                  options={(["event", "user"] as const).map((s) => ({
                    value: s,
                    label: t(`filter.scope.${s}` as MessageKey),
                  }))}
                  onChange={(scope) =>
                    put({ props: (c.props ?? []).map((x, j) => (j === i ? { ...x, scope } : x)) })
                  }
                  className="w-28"
                />
                <SuggestField
                  label={t("correlation.prop", { n: i + 1 })}
                  value={pr.prop}
                  items={vocab.props}
                  onChange={(prop) =>
                    put({ props: (c.props ?? []).map((x, j) => (j === i ? { ...x, prop } : x)) })
                  }
                  className="w-44"
                />
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("correlation.prop_remove", { n: i + 1 })}
                  onClick={() => put({ props: (c.props ?? []).filter((_, j) => j !== i) })}
                >
                  <X aria-hidden />
                </Button>
              </li>
            ))}
          </ul>
          <Button
            variant="outline"
            size="xs"
            className="self-start"
            disabled={(c.props ?? []).length >= 10}
            onClick={() => put({ props: [...(c.props ?? []), { scope: "event", prop: "" }] })}
          >
            <Plus aria-hidden />
            {t("correlation.prop_add")}
          </Button>
        </Labelled>
      )}
      {c.type !== "properties" && c.type !== "user_properties" && (
        <TextField
          label={t("correlation.exclude_events")}
          value={(c.exclude_events ?? []).join(", ")}
          placeholder="$pageleave, $autocapture"
          onChange={(s) => put({ exclude_events: list(s) })}
          className="w-80"
        />
      )}
    </Section>
  );
}
