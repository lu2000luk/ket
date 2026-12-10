// The product metric editor (21 §5.4, #406): name, source and measure from `product_metrics.sources`, labels (the
// source's plus prop.<key> for events and users), the params the measure takes (event, property, saved insight,
// gauge window, histogram buckets, label filters), interval, max_series, history and the enabled switch, with a
// preview (`product_metrics.preview`: the guard estimate against the env cap and the current values). It builds the
// `product_metrics.create` / `.update` input; the server validates (errors show in the sheet).
import { Plus, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetClose,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { errorMessage } from "@/lib/toast";

export type Kind = "counter" | "gauge" | "histogram";

export type Series = {
  labels: Record<string, string>;
  value?: number;
  count?: number;
  sum?: number;
  buckets?: number[];
};

export interface ProductMetric {
  id: string;
  env_id: string;
  name: string;
  family: string;
  source: string;
  measure: string;
  kind: Kind;
  unit: string | null;
  params: Record<string, unknown>;
  labels: string[];
  interval_s: number;
  max_series: number;
  store: boolean;
  enabled: boolean;
  description: string | null;
  series_count: number;
  dropped_total: number;
  estimate: number;
  computed_at: string | null;
  reset_at: string;
  last_error: string | null;
}

export type Measure = {
  key: string;
  title: string;
  kind: Kind;
  unit: string | null;
  requires: string[];
  default_window_s: number | null;
};

export type Source = {
  key: string;
  title: string;
  measures: Measure[];
  labels: string[];
  property_labels: boolean;
  params: string[];
};

type Preview = {
  estimate: number;
  env_series: number;
  env_cap: number;
  series: number;
  dropped: number;
  values: Series[];
};

export interface Draft {
  name: string;
  description: string;
  source: string;
  measure: string;
  labels: string[];
  propLabels: string;
  event: string;
  property: string;
  insight_id: string;
  window_s: number | null;
  buckets: string;
  filters: [string, string][];
  interval_s: number;
  max_series: number;
  store: boolean;
  enabled: boolean;
}

export const emptyDraft = (): Draft => ({
  name: "",
  description: "",
  source: "events",
  measure: "count",
  labels: [],
  propLabels: "",
  event: "",
  property: "",
  insight_id: "",
  window_s: null,
  buckets: "",
  filters: [],
  interval_s: 60,
  max_series: 1000,
  store: true,
  enabled: true,
});

const str = (v: unknown) => (typeof v === "string" ? v : "");

export const draftOf = (m: ProductMetric): Draft => ({
  name: m.name,
  description: m.description ?? "",
  source: m.source,
  measure: m.measure,
  labels: m.labels.filter((l) => !l.startsWith("prop.")),
  propLabels: m.labels
    .filter((l) => l.startsWith("prop."))
    .map((l) => l.slice(5))
    .join(", "),
  event: str(m.params.event),
  property: str(m.params.property),
  insight_id: str(m.params.insight_id),
  window_s: typeof m.params.window_s === "number" ? m.params.window_s : null,
  buckets: Array.isArray(m.params.buckets) ? m.params.buckets.join(", ") : "",
  filters: Object.entries((m.params.filters as Record<string, string>) ?? {}),
  interval_s: m.interval_s,
  max_series: m.max_series,
  store: m.store,
  enabled: m.enabled,
});

const list = (s: string) =>
  s
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);

/** The create / update / preview input of a draft (without env_id and id), with only the params `measure` takes. */
export function inputOf(d: Draft, measure: Measure | undefined, source: Source | undefined) {
  const params: Record<string, unknown> = {};
  const takes = (p: string) => source?.params.includes(p) ?? false;
  if (d.source === "insight") params.insight_id = d.insight_id;
  if (d.source === "events" && d.event.trim()) params.event = d.event.trim();
  if (measure?.requires.includes("property")) params.property = d.property.trim();
  if (measure?.kind === "gauge" && takes("window_s") && d.window_s) params.window_s = d.window_s;
  if (measure?.kind === "histogram" && takes("buckets") && d.buckets.trim())
    params.buckets = list(d.buckets).map(Number);
  const filters = d.filters.filter(([k]) => k);
  if (filters.length > 0 && takes("filters")) params.filters = Object.fromEntries(filters);
  const props = source?.property_labels ? list(d.propLabels).map((k) => `prop.${k}`) : [];
  return {
    name: d.name.trim(),
    description: d.description.trim() || null,
    source: d.source,
    measure: d.measure,
    labels: [...d.labels.filter((l) => source?.labels.includes(l)), ...props],
    params,
    interval_s: d.interval_s,
    max_series: d.max_series,
    store: d.store,
    enabled: d.enabled,
  };
}

const UNITS: Record<string, string> = { ms: "_milliseconds", usd: "_usd", tokens: "_tokens" };

/** `ket_<name>` plus the unit suffix, as the server exports it. */
export function familyOf(name: string, unit: string | null) {
  const base = `ket_${name || "<name>"}`;
  const suffix = (unit && UNITS[unit]) || "";
  return base.endsWith(suffix) ? base : base + suffix;
}

export function duration(s: number) {
  if (s % 86_400 === 0) return t("pm.days", { n: s / 86_400 });
  if (s % 3600 === 0) return t("pm.hours", { n: s / 3600 });
  if (s % 60 === 0) return t("pm.minutes", { n: s / 60 });
  return t("pm.seconds", { n: s });
}

const INTERVALS = [15, 30, 60, 300, 900, 3600];
const WINDOWS = [300, 900, 3600, 21_600, 86_400, 604_800];

const withCurrent = (opts: number[], v: number) => (opts.includes(v) ? opts : [...opts, v]);

export function MetricSheet({
  open,
  onOpenChange,
  initial,
  editing,
  envId,
  projectId,
  sources,
  onSubmit,
  pending,
  error,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  initial: Draft;
  /** the metric being edited, left out of the env estimate in the preview */
  editing: ProductMetric | null;
  envId: string;
  projectId: string;
  sources: Source[];
  onSubmit: (input: ReturnType<typeof inputOf>) => void;
  pending?: boolean;
  error?: unknown;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:40rem]">
        {/* remount per opened metric so the form starts from it */}
        {open && (
          <MetricForm
            initial={initial}
            editing={editing}
            envId={envId}
            projectId={projectId}
            sources={sources}
            onSubmit={onSubmit}
            pending={pending}
            error={error}
          />
        )}
      </SheetPopup>
    </Sheet>
  );
}

function MetricForm({
  initial,
  editing,
  envId,
  projectId,
  sources,
  onSubmit,
  pending,
  error,
}: {
  initial: Draft;
  editing: ProductMetric | null;
  envId: string;
  projectId: string;
  sources: Source[];
  onSubmit: (input: ReturnType<typeof inputOf>) => void;
  pending?: boolean;
  error?: unknown;
}) {
  const [d, setD] = useState<Draft>(initial);
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setD((x) => ({ ...x, [k]: v }));
  const source = sources.find((s) => s.key === d.source);
  const measure = source?.measures.find((m) => m.key === d.measure);
  const takes = (p: string) => source?.params.includes(p) ?? false;
  const preview = useOpMutation<Preview>("product_metrics.preview");
  const insights = useOpQuery<{ insights: SavedInsight[] }>(
    "insights.list",
    { project_id: projectId },
    { enabled: d.source === "insight" },
  );

  function pickSource(key: string) {
    const s = sources.find((x) => x.key === key);
    setD((x) => ({
      ...x,
      source: key,
      measure: s?.measures[0]?.key ?? "",
      labels: [],
      filters: [],
    }));
    preview.reset();
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    onSubmit(inputOf(d, measure, source));
  }

  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{editing ? t("pm.edit") : t("pm.new")}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-5">
        <Field>
          <FieldLabel>{t("pm.name")}</FieldLabel>
          <Input
            required
            maxLength={100}
            pattern="[a-z][a-z0-9_]*"
            value={d.name}
            onChange={(e) => set("name", e.target.value)}
          />
          <FieldDescription>
            {t("pm.name_help", { family: familyOf(d.name, measure?.unit ?? null) })}
          </FieldDescription>
        </Field>
        <div className="flex flex-wrap items-end gap-4">
          <Field className="w-auto">
            <FieldLabel>{t("pm.source")}</FieldLabel>
            <Choice
              label={t("pm.source")}
              value={d.source}
              options={sources.map((s) => ({ value: s.key, label: s.title }))}
              onChange={pickSource}
            />
          </Field>
          <Field className="w-auto">
            <FieldLabel>{t("pm.measure")}</FieldLabel>
            <Choice
              label={t("pm.measure")}
              value={d.measure}
              options={(source?.measures ?? []).map((m) => ({
                value: m.key,
                label: `${m.title} · ${t(`pm.kind.${m.kind}` as MessageKey)}`,
              }))}
              onChange={(v) => set("measure", v)}
            />
          </Field>
        </div>

        {d.source === "insight" && (
          <Field>
            <FieldLabel>{t("pm.insight")}</FieldLabel>
            <Picker
              label={t("pm.insight")}
              value={d.insight_id || null}
              onChange={(v) => set("insight_id", v ?? "")}
              options={(insights.data?.insights ?? [])
                .filter((i) => i.query.kind === "trends")
                .map((i) => ({ value: i.id, label: i.name }))}
            />
          </Field>
        )}
        {d.source === "events" && (
          <Field>
            <FieldLabel>{t("pm.event")}</FieldLabel>
            <Input maxLength={200} value={d.event} onChange={(e) => set("event", e.target.value)} />
            <FieldDescription>{t("pm.event_help")}</FieldDescription>
          </Field>
        )}
        {measure?.requires.includes("property") && (
          <Field>
            <FieldLabel>{t("pm.property")}</FieldLabel>
            <Input
              required
              maxLength={200}
              value={d.property}
              onChange={(e) => set("property", e.target.value)}
            />
          </Field>
        )}
        {measure?.kind === "gauge" && takes("window_s") && (
          <Field className="w-auto">
            <FieldLabel>{t("pm.window")}</FieldLabel>
            <Choice
              label={t("pm.window")}
              value={String(d.window_s ?? measure.default_window_s ?? d.interval_s)}
              options={withCurrent(
                WINDOWS,
                d.window_s ?? measure.default_window_s ?? d.interval_s,
              ).map((s) => ({ value: String(s), label: duration(s) }))}
              onChange={(v) => set("window_s", Number(v))}
            />
          </Field>
        )}
        {measure?.kind === "histogram" && takes("buckets") && (
          <Field>
            <FieldLabel>{t("pm.buckets")}</FieldLabel>
            <Input
              inputMode="decimal"
              placeholder="5, 10, 25, 50, 100, 250, 500, 1000"
              value={d.buckets}
              onChange={(e) => set("buckets", e.target.value)}
            />
            <FieldDescription>{t("pm.buckets_help")}</FieldDescription>
          </Field>
        )}

        {source && source.labels.length > 0 && (
          <Field>
            <FieldLabel>{t("pm.labels")}</FieldLabel>
            <Picker
              multiple
              chips
              max={10}
              label={t("pm.labels")}
              placeholder={t("pm.no_labels")}
              value={d.labels}
              onChange={(v) => set("labels", v)}
              options={source.labels.map((l) => ({ value: l, label: l }))}
            />
          </Field>
        )}
        {source?.property_labels && (
          <Field>
            <FieldLabel>{t("pm.property_labels")}</FieldLabel>
            <Input
              placeholder="plan, country"
              value={d.propLabels}
              onChange={(e) => set("propLabels", e.target.value)}
            />
            <FieldDescription>{t("pm.property_labels_help")}</FieldDescription>
          </Field>
        )}

        {source && takes("filters") && (
          <fieldset className="flex flex-col gap-2">
            <legend className="mb-1 font-medium text-sm">{t("pm.filters")}</legend>
            {d.filters.map(([k, v], i) => (
              // biome-ignore lint/a11y/useSemanticElements: a labelled group of inputs, not a form section
              <div
                // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional and edited in place
                key={i}
                role="group"
                aria-label={t("pm.filter_n", { n: i + 1 })}
                className="flex items-center gap-2 rounded-md border p-2"
              >
                <Choice
                  label={t("pm.labels")}
                  value={k}
                  options={source.labels.map((l) => ({ value: l, label: l }))}
                  onChange={(nk) =>
                    set(
                      "filters",
                      d.filters.map((f, j) => (j === i ? [nk, f[1]] : f)),
                    )
                  }
                />
                <Input
                  aria-label={t("pm.filter_value")}
                  placeholder={t("pm.filter_placeholder")}
                  maxLength={200}
                  value={v}
                  onChange={(e) =>
                    set(
                      "filters",
                      d.filters.map((f, j) => (j === i ? [f[0], e.target.value] : f)),
                    )
                  }
                />
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("pm.remove", { what: t("pm.filter_n", { n: i + 1 }) })}
                  onClick={() =>
                    set(
                      "filters",
                      d.filters.filter((_, j) => j !== i),
                    )
                  }
                >
                  <X aria-hidden />
                </Button>
              </div>
            ))}
            {d.filters.length < 20 && source.labels.length > 0 && (
              <div>
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  onClick={() => set("filters", [...d.filters, [source.labels[0], ""]])}
                >
                  <Plus aria-hidden />
                  {t("pm.add_filter")}
                </Button>
              </div>
            )}
          </fieldset>
        )}

        <div className="flex flex-wrap items-end gap-4">
          <Field className="w-auto">
            <FieldLabel>{t("pm.interval")}</FieldLabel>
            <Choice
              label={t("pm.interval")}
              value={String(d.interval_s)}
              options={withCurrent(INTERVALS, d.interval_s).map((s) => ({
                value: String(s),
                label: duration(s),
              }))}
              onChange={(v) => set("interval_s", Number(v))}
            />
          </Field>
          {d.labels.length + list(d.propLabels).length > 0 && (
            <Field className="w-32">
              <FieldLabel>{t("pm.max_series")}</FieldLabel>
              <Input
                type="number"
                min={1}
                max={50_000}
                value={d.max_series}
                onChange={(e) => set("max_series", Number(e.target.value))}
              />
            </Field>
          )}
          <Label className="flex h-8 items-center gap-2">
            <Switch checked={d.store} onCheckedChange={(v) => set("store", v)} />
            {t("pm.store")}
          </Label>
          <Label className="flex h-8 items-center gap-2">
            <Switch checked={d.enabled} onCheckedChange={(v) => set("enabled", v)} />
            {t("pm.enabled")}
          </Label>
        </div>
        {d.labels.length + list(d.propLabels).length > 0 && (
          <p className="-mt-3 text-meta text-muted-foreground">{t("pm.max_series_help")}</p>
        )}
        <OptionalFields>
          <OptionalField label={t("pm.description")} set={d.description !== ""}>
            <Field>
              <FieldLabel>{t("pm.description")}</FieldLabel>
              <Textarea
                rows={2}
                maxLength={500}
                value={d.description}
                onChange={(e) => set("description", e.target.value)}
              />
            </Field>
          </OptionalField>
        </OptionalFields>

        <div className="flex flex-col gap-3">
          <div>
            <Button
              type="button"
              variant="outline"
              size="sm"
              loading={preview.isPending}
              onClick={() => {
                const { name: _n, description: _d, ...def } = inputOf(d, measure, source);
                preview.mutate({ env_id: envId, ...(editing ? { id: editing.id } : {}), ...def });
              }}
            >
              {t("pm.preview")}
            </Button>
          </div>
          {preview.error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(preview.error)}
            </p>
          )}
          {preview.data && <PreviewResult p={preview.data} kind={measure?.kind} />}
        </div>

        {error != null && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {errorMessage(error)}
          </p>
        )}
      </SheetBody>
      <SheetFooter>
        <SheetClose render={<Button variant="outline" />}>{t("common.cancel")}</SheetClose>
        <Button type="submit" loading={pending}>
          {t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

export const seriesLabel = (labels: Record<string, string>) =>
  Object.entries(labels)
    .map(([k, v]) => `${k}=${v}`)
    .join(", ") || "—";

export const seriesValue = (s: Series) =>
  s.count != null
    ? `${formatNumber(s.count)} · Σ ${formatNumber(s.sum ?? 0)}`
    : formatNumber(s.value ?? 0);

function PreviewResult({ p, kind }: { p: Preview; kind?: Kind }) {
  const over = p.estimate + p.env_series > p.env_cap;
  return (
    <div className="flex flex-col gap-2 text-sm" aria-live="polite">
      <p className={over ? "text-destructive-foreground" : "text-muted-foreground"}>
        {t("pm.preview_cap", {
          estimate: formatNumber(p.estimate),
          used: formatNumber(p.env_series),
          cap: formatNumber(p.env_cap),
        })}{" "}
        {t("pm.preview_now", { series: formatNumber(p.series), dropped: formatNumber(p.dropped) })}
      </p>
      {p.values.length === 0 ? (
        <p className="text-muted-foreground">{t("pm.no_values")}</p>
      ) : (
        <table className="w-full text-sm">
          <thead className="text-left text-meta text-muted-foreground">
            <tr>
              <th className="py-1 font-medium">{t("pm.series")}</th>
              <th className="py-1 text-right font-medium">
                {kind === "histogram" ? t("pm.kind.histogram") : t("pm.value")}
              </th>
            </tr>
          </thead>
          <tbody>
            {p.values.slice(0, 20).map((s) => (
              <tr key={seriesLabel(s.labels)} className="border-t">
                <td className="max-w-0 truncate py-1.5 font-mono text-meta">
                  {seriesLabel(s.labels)}
                </td>
                <td className="py-1.5 text-right tabular-nums">{seriesValue(s)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </div>
  );
}
