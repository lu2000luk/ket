// External-query tiles (12 §7.2, #241): a query on a prometheus, loki or tempo connector, run through
// `connectors.query` under the dashboard's range. Series draw as a time series (or a table / bar list for an instant
// query), Loki log streams as a log list, a Tempo search as a trace table whose rows open the waterfall, and one trace
// as the waterfall itself. `$__interval`, `$__rate_interval`, `$__range` and `${param}` in the query are replaced
// the way Grafana writes them.

import { type FormEvent, useMemo, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { BarList } from "@/components/charts/bar-list";
import { DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { TimeSeries, type TimeSeriesMode } from "@/components/charts/time-series";
import { Choice } from "@/components/data/parts";
import { rangeBounds } from "@/components/filter-bar";
import { Waterfall } from "@/components/otel/waterfall";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { fmtDuration, type Trace } from "@/lib/otel";
import { cn } from "@/lib/utils";
import type { TileContext } from "./tile";

export type ExternalOp = "query_range" | "query" | "logs" | "search" | "trace";
export type ExternalKind = "prometheus" | "loki" | "tempo";
export const EXTERNAL_KINDS: ExternalKind[] = ["prometheus", "loki", "tempo"];
/** What each kind can run in a tile (the first is its default). */
export const EXTERNAL_OPS: Record<ExternalKind, ExternalOp[]> = {
  prometheus: ["query_range", "query"],
  loki: ["logs", "query_range"],
  tempo: ["search", "trace"],
};
export type ExternalMode = TimeSeriesMode | "table";

export interface ExternalConfig {
  connector: string;
  op: ExternalOp;
  query: string;
  step?: number | string;
  limit?: number;
}

interface PromSeries {
  labels: Record<string, string>;
  points: [number, number | null][];
}
interface ExternalResult {
  result_type?: string;
  series?: PromSeries[];
  streams?: { labels: Record<string, string>; entries: [number, string][] }[];
  traces?: {
    trace_id: string;
    root_service: string | null;
    root_name: string | null;
    start: number | null;
    duration_ms: number | null;
  }[];
  spans?: unknown[];
  truncated?: boolean;
}

const HOURS: Record<string, number> = { "1h": 1, "24h": 24, "7d": 168, "30d": 720, "90d": 2160 };

/** The automatic step: about 250 points over the range, never under a second. */
export const autoStep = (rangeS: number) => Math.max(Math.ceil(rangeS / 250), 1);

const stepSeconds = (step: number | string | undefined, rangeS: number): number => {
  if (typeof step === "number") return step;
  const m = /^(\d+)(ms|s|m|h|d)$/.exec(step ?? "");
  if (!m) return autoStep(rangeS);
  const unit = { ms: 0.001, s: 1, m: 60, h: 3600, d: 86_400 }[m[2] as "s"];
  return Number(m[1]) * unit;
};

/** The query with Grafana-style variables replaced: `$__interval` (the step), `$__rate_interval` (4 steps, at least
 * a minute), `$__range` and `${param}` (a dashboard param, with `\` and `"` backslash-escaped so a value stays inside
 * a quoted label matcher; unknown ones stay). */
export function interpolate(
  query: string,
  stepS: number,
  rangeS: number,
  params: Record<string, unknown> = {},
): string {
  return query
    .replaceAll("$__rate_interval", `${Math.max(stepS * 4, 60)}s`)
    .replaceAll("$__interval", `${stepS}s`)
    .replaceAll("$__range", `${rangeS}s`)
    .replace(/\$\{(\w+)\}/g, (m, k: string) =>
      k in params ? String(params[k]).replace(/[\\"]/g, "\\$&") : m,
    );
}

/** The `connectors.query` input of an external tile under the dashboard's range (`now` for tests). */
export function externalInput(
  config: ExternalConfig,
  ctx: Pick<TileContext, "envId" | "range" | "variables">,
  now = Date.now(),
) {
  const rangeS = HOURS[ctx.range] * 3600;
  const b = rangeBounds(ctx.range, now);
  const start = Math.floor(Date.parse(b.from) / 1000);
  const end = Math.floor(Date.parse(b.to) / 1000);
  const step = stepSeconds(config.step, rangeS);
  const query = interpolate(config.query, step, rangeS, ctx.variables.params);
  const limit = config.limit ? { limit: config.limit } : {};
  const payload =
    config.op === "trace"
      ? { id: query.trim() }
      : config.op === "query"
        ? { query, time: end }
        : config.op === "query_range"
          ? { query, start, end, step }
          : { query, start, end, ...limit };
  return { env_id: ctx.envId, id: config.connector, kind_op: config.op, payload };
}

/** A series' name: the value of its only label, else `k=v, …`, else the query's own name. */
export const seriesLabel = (labels: Record<string, string>, fallback: string) => {
  const entries = Object.entries(labels).filter(([k]) => k !== "__name__");
  if (entries.length === 0) return labels.__name__ ?? fallback;
  if (entries.length === 1) return entries[0][1];
  return entries.map(([k, v]) => `${k}=${v}`).join(", ");
};

/** Series as chart columns: the union of their timestamps, null where a series has no sample. */
export function seriesColumns(series: PromSeries[], fallback: string): Columns {
  const xs = [...new Set(series.flatMap((s) => s.points.map((p) => p[0])))].sort((a, b) => a - b);
  const at = new Map(xs.map((x, i) => [x, i]));
  const ys = series.map((s) => {
    const row: (number | null)[] = xs.map(() => null);
    for (const [x, v] of s.points) row[at.get(x) ?? 0] = v;
    return row;
  });
  return { xs, ys, labels: series.map((s) => seriesLabel(s.labels, fallback)) };
}

const timeText = (s: number) =>
  new Date(s * 1000).toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });

export function ExternalTileBody({
  tile,
  ctx,
  tick,
  height,
  asTable,
}: {
  tile: Tile;
  ctx: TileContext;
  tick: number;
  height: number;
  asTable?: boolean;
}) {
  const config = tile.config as unknown as ExternalConfig;
  // the bounds move with "Refresh": the tick is part of the key, so each refresh asks for a fresh window
  // biome-ignore lint/correctness/useExhaustiveDependencies: tick re-reads the clock
  const input = useMemo(
    () => externalInput(config, ctx),
    [config, ctx.envId, ctx.range, ctx.variables, tick],
  );
  const run = useOpQuery<{ result: ExternalResult }>("connectors.query", input, {
    staleTime: 0,
    refetchOnWindowFocus: false,
  });
  const [trace, setTrace] = useState<string | null>(null);
  if (run.isError)
    return <QueryError error={run.error} retry={() => void run.refetch()} className="m-4" />;
  if (!run.data) return <ChartSkeleton height={Math.max(height - 8, 40)} />;
  const r = run.data.result;
  const mode = ((tile.viz?.mode as ExternalMode | undefined) ?? "line") as ExternalMode;
  const name = tile.title || config.query;

  if (r.spans) return <Waterfall trace={r as unknown as Trace} />;

  if (r.traces) {
    if (r.traces.length === 0)
      return <EmptyState variant="no-results" title={t("ext.no_traces")} />;
    return (
      <>
        <ul className="flex flex-col divide-y" aria-label={name}>
          {r.traces.map((x) => (
            <li key={x.trace_id}>
              <button
                type="button"
                onClick={() => setTrace(x.trace_id)}
                className="flex w-full min-w-0 items-center gap-3 rounded-md py-1.5 text-start text-sm outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring"
              >
                <span className="min-w-0 flex-1 truncate">
                  {x.root_name || x.trace_id}
                  <span className="ms-2 text-muted-foreground">{x.root_service}</span>
                </span>
                <span className="shrink-0 text-muted-foreground text-xs tabular-nums">
                  {x.start != null && timeText(x.start)}
                </span>
                <span className="w-16 shrink-0 text-end tabular-nums">
                  {x.duration_ms != null && fmtDuration(x.duration_ms)}
                </span>
              </button>
            </li>
          ))}
        </ul>
        <TraceSheet
          envId={ctx.envId}
          connector={config.connector}
          traceId={trace}
          onClose={() => setTrace(null)}
        />
      </>
    );
  }

  if (r.streams) {
    const lines = r.streams
      .flatMap((s) => s.entries.map(([ts, line]) => ({ ts, line, labels: s.labels })))
      .sort((a, b) => b.ts - a.ts);
    if (lines.length === 0) return <EmptyState variant="no-results" title={t("ext.no_lines")} />;
    return (
      <ol className="flex flex-col font-mono text-xs" aria-label={name}>
        {lines.map((l, i) => (
          // biome-ignore lint/suspicious/noArrayIndexKey: log lines may repeat
          <li key={i} className="flex min-w-0 gap-3 border-b py-1 last:border-b-0">
            <time className="shrink-0 text-muted-foreground tabular-nums">{timeText(l.ts)}</time>
            <span className="min-w-0 flex-1 truncate" title={l.line}>
              {l.line}
            </span>
          </li>
        ))}
      </ol>
    );
  }

  const series = r.series ?? [];
  if (series.length === 0 || series.every((s) => s.points.length === 0))
    return <EmptyState variant="no-results" title={t("ext.no_series")} />;

  // an instant query: one value per series
  if (r.result_type !== "matrix") {
    const rows = series.map((s) => ({
      label: seriesLabel(s.labels, name),
      value: s.points.at(-1)?.[1] ?? null,
    }));
    return asTable || mode === "table" ? (
      <DataTable
        caption={name}
        columns={[t("ext.series"), t("ext.value")]}
        rows={rows.map((x) => [x.label, x.value])}
      />
    ) : (
      <BarList rows={rows} label={name} />
    );
  }

  const cols = seriesColumns(series, name);
  if (asTable || mode === "table")
    return (
      <DataTable
        caption={name}
        columns={[t("ext.time"), ...cols.labels]}
        rows={cols.xs.map((x, i) => [timeText(x), ...cols.ys.map((y) => y[i])])}
      />
    );
  return (
    <TimeSeries
      cols={cols}
      mode={mode}
      label={name}
      height={Math.max(height - 8, 80)}
      legend={series.length > 1}
    />
  );
}

/** The trace sheet's header as on the `otel.trace` page: the root span's name, the id in mono, then duration, span
 * count, errors and services. */
function TraceFacts({ traceId, trace }: { traceId: string | null; trace?: Trace }) {
  const root = trace?.spans?.find((s) => !s.parent_span_id) ?? trace?.spans?.[0];
  return (
    <>
      <SheetTitle className={cn("truncate", !root && "font-mono")}>
        {root?.name ?? traceId}
      </SheetTitle>
      {root && (
        <SheetDescription className="truncate font-mono text-xs">{traceId}</SheetDescription>
      )}
      {trace && (
        <p className="flex min-w-0 items-center gap-3 text-muted-foreground text-sm">
          <span className="tabular-nums">{fmtDuration(trace.duration_ms)}</span>
          <span className="tabular-nums">
            {t("otel.n_spans", { n: formatNumber(trace.span_count) })}
          </span>
          {trace.error_count > 0 && (
            <StatusBadge
              tone="error"
              label={t(trace.error_count === 1 ? "otel.n_errors_one" : "otel.n_errors", {
                n: formatNumber(trace.error_count),
              })}
            />
          )}
          <span className="min-w-0 truncate">{(trace.services ?? []).join(", ")}</span>
        </p>
      )}
    </>
  );
}

function TraceSheet({
  envId,
  connector,
  traceId,
  onClose,
}: {
  envId: string;
  connector: string;
  traceId: string | null;
  onClose: () => void;
}) {
  const q = useOpQuery<{ result: Trace }>(
    "connectors.query",
    { env_id: envId, id: connector, kind_op: "trace", payload: { id: traceId } },
    { enabled: !!traceId, staleTime: 60_000 },
  );
  return (
    <Sheet open={!!traceId} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" size="lg">
        <SheetHeader>
          <TraceFacts traceId={traceId} trace={q.data?.result} />
        </SheetHeader>
        <SheetBody>
          {q.isError ? (
            <QueryError error={q.error} retry={() => void q.refetch()} className="m-0" />
          ) : q.data ? (
            <Waterfall trace={q.data.result} />
          ) : (
            <ChartSkeleton height={240} />
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

const OP_LABEL: Record<ExternalOp, MessageKey> = {
  query_range: "ext.op_query_range",
  query: "ext.op_query",
  logs: "ext.op_logs",
  search: "ext.op_search",
  trace: "ext.op_trace",
};
const MODES: ExternalMode[] = ["line", "area", "bar", "stacked", "table"];

export interface ExternalTileValue {
  title: string;
  config: ExternalConfig;
  mode: ExternalMode;
}

/** Adds or edits an external tile: the connector, what to run, the query, an optional step or line limit. */
export function ExternalTileDialog({
  open,
  projectId,
  initial,
  onClose,
  onSave,
}: {
  open: boolean;
  projectId: string;
  initial?: Tile;
  onClose: () => void;
  onSave: (v: ExternalTileValue) => Promise<unknown>;
}) {
  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        {open && (
          <ExternalForm projectId={projectId} initial={initial} onClose={onClose} onSave={onSave} />
        )}
      </DialogPopup>
    </Dialog>
  );
}

function ExternalForm({
  projectId,
  initial,
  onClose,
  onSave,
}: {
  projectId: string;
  initial?: Tile;
  onClose: () => void;
  onSave: (v: ExternalTileValue) => Promise<unknown>;
}) {
  const init = initial?.config as unknown as ExternalConfig | undefined;
  const list = useOpQuery<{ connectors: { id: string; name: string; kind: string }[] }>(
    "connectors.list",
    { project_id: projectId, limit: 200 },
  );
  const connectors = (list.data?.connectors ?? []).filter((c) =>
    EXTERNAL_KINDS.includes(c.kind as ExternalKind),
  );
  const [connector, setConnector] = useState(init?.connector ?? "");
  const kind = (connectors.find((c) => c.name === connector)?.kind ?? "prometheus") as ExternalKind;
  const ops = EXTERNAL_OPS[kind];
  const [op, setOp] = useState<ExternalOp>(init?.op ?? "query_range");
  const shownOp = ops.includes(op) ? op : ops[0];
  const [title, setTitle] = useState(initial?.title ?? "");
  const [query, setQuery] = useState(init?.query ?? "");
  const [step, setStep] = useState(init?.step == null ? "" : String(init.step));
  const [limit, setLimit] = useState(init?.limit == null ? "" : String(init.limit));
  const [mode, setMode] = useState<ExternalMode>(
    (initial?.viz?.mode as ExternalMode | undefined) ?? "line",
  );
  const [busy, setBusy] = useState(false);
  const series = shownOp === "query_range" || shownOp === "query";
  const lines = shownOp === "logs" || shownOp === "search";

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    try {
      const n = Number(step);
      await onSave({
        title: title.trim(),
        mode,
        config: {
          connector,
          op: shownOp,
          query: query.trim(),
          ...(shownOp === "query_range" && step.trim()
            ? { step: Number.isFinite(n) && n > 0 ? n : step.trim() }
            : {}),
          ...(lines && limit.trim() ? { limit: Number(limit) } : {}),
        },
      });
      onClose();
    } catch {
      // the caller shows the error
    } finally {
      setBusy(false);
    }
  }

  return (
    <form onSubmit={(e) => void submit(e)}>
      <DialogHeader>
        <DialogTitle>{initial ? t("ext.edit") : t("ext.add")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("ext.connector")}</FieldLabel>
          <Picker
            label={t("ext.connector")}
            className="w-full"
            options={connectors.map((c) => ({
              value: c.name,
              label: c.name,
              hint: c.kind,
              icon: kindIcon(c.kind),
            }))}
            value={connector || null}
            onChange={(v) => setConnector(v ?? "")}
            placeholder={t("ext.connector_pick")}
            empty={t("ext.no_connectors")}
          />
        </Field>
        <div className="flex flex-wrap items-end gap-3">
          <Field className="w-48">
            <FieldLabel>{t("ext.op")}</FieldLabel>
            <Choice
              label={t("ext.op")}
              value={shownOp}
              className="w-full"
              options={ops.map((o) => ({ value: o, label: t(OP_LABEL[o]) }))}
              onChange={(v) => setOp(v as ExternalOp)}
            />
          </Field>
          {series && (
            <Field className="w-36">
              <FieldLabel>{t("ext.display")}</FieldLabel>
              <Choice
                label={t("ext.display")}
                value={mode}
                className="w-full"
                options={MODES.map((m) => ({ value: m, label: t(`ext.mode_${m}` as MessageKey) }))}
                onChange={(v) => setMode(v as ExternalMode)}
              />
            </Field>
          )}
          {shownOp === "query_range" && (
            <Field className="w-28">
              <FieldLabel>{t("ext.step")}</FieldLabel>
              <Input
                value={step}
                onChange={(e) => setStep(e.target.value)}
                placeholder={t("ext.auto")}
                pattern="\d+(ms|s|m|h|d)|\d+(\.\d+)?"
              />
            </Field>
          )}
          {lines && (
            <Field className="w-28">
              <FieldLabel>{t("ext.limit")}</FieldLabel>
              <Input
                type="number"
                min={1}
                max={kind === "tempo" ? 100 : 5000}
                value={limit}
                onChange={(e) => setLimit(e.target.value)}
                placeholder={kind === "tempo" ? "20" : "100"}
              />
            </Field>
          )}
        </div>
        <Field>
          <FieldLabel>{shownOp === "trace" ? t("ext.trace_id") : t("ext.query")}</FieldLabel>
          {shownOp === "trace" ? (
            <Input
              required
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              className="font-mono"
              pattern="[0-9a-fA-F]{1,32}"
            />
          ) : (
            <Textarea
              required
              rows={5}
              maxLength={16_000}
              spellCheck={false}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder={
                kind === "loki"
                  ? '{app="api"} |= "error"'
                  : kind === "tempo"
                    ? "{ duration > 1s }"
                    : "sum by (job) (rate(http_requests_total[$__rate_interval]))"
              }
              className="font-mono"
            />
          )}
          {shownOp !== "trace" && <FieldDescription>{t("ext.query_help")}</FieldDescription>}
        </Field>
        <Field>
          <FieldLabel>
            {t("dash.tile_title")}{" "}
            <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
          </FieldLabel>
          <Input value={title} onChange={(e) => setTitle(e.target.value)} maxLength={200} />
        </Field>
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button type="submit" loading={busy} disabled={!connector}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}
