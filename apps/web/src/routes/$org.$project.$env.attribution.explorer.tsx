// Attribution explorer (22 §10.5, R-41b, #541): one goal under every attribution model side by side (attribution.compare)
// with influenced counts and a chart comparing the models, and the top conversion paths (attribution.paths).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { ChevronRight, SlidersHorizontal, Target } from "lucide-react";
import { Bars } from "@/components/charts/bars";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { fmtDuration, fmtRatio } from "@/components/charts/format";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { SuggestField } from "@/components/insights/fields";
import { useVocab } from "@/components/insights/vocab";
import { money, type SpendSettings } from "@/components/marketing/ad-spend";
import { attributionTabs, MODELS, RANGES } from "@/components/marketing/attribution";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel } from "@/components/page";
import { ChartPanelSkeleton, EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Switch } from "@/components/ui/switch";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatNumber, locale, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

const BYS = ["channel", "channel_source", "source", "campaign"] as const;
const PATH_BYS = ["channel", "source", "campaign"] as const;
const LOOKBACKS = ["7", "14", "30", "60", "90", "180"] as const;
const METRICS = ["conversions", "conversion_rate", "value"] as const;
const LENGTHS = ["1", "2", "3", "4", "5"] as const;

type Metric = (typeof METRICS)[number];

// one fixed decimal per column, so credit sums and shares line up
const oneDecimal = new Intl.NumberFormat(locale, {
  minimumFractionDigits: 1,
  maximumFractionDigits: 1,
});
const sharePct = new Intl.NumberFormat(locale, {
  style: "percent",
  minimumFractionDigits: 1,
  maximumFractionDigits: 1,
});
const fmtShare = (v: number | null | undefined) => (v == null ? "—" : sharePct.format(v));
/** `30m`, `3d` rather than `30m 0s`, `3d 0h` */
const fmtSpan = (s: number | null) => fmtDuration(s).replace(/ 0(h|m|s)$/, "");
/** An env default goal in the goal picker (a saved goal); anything else is an event name. */
const GOAL_PREFIX = "goal:";

export interface ExplorerSearch {
  range?: (typeof RANGES)[number];
  goal?: string;
  by?: (typeof BYS)[number];
  lookback?: (typeof LOOKBACKS)[number];
  view?: "paths";
  metric?: Metric;
  len?: (typeof LENGTHS)[number];
  /** "include": Direct sessions are touches */
  direct?: "include";
  unattributed?: "1";
  repeat?: "1";
  tests?: "include";
}

const pick = <T extends string>(list: readonly T[], v: unknown): T | undefined =>
  list.includes(v as T) ? (v as T) : undefined;

export function parseExplorerSearch(s: Record<string, unknown>): ExplorerSearch {
  const out: ExplorerSearch = {
    range: pick(RANGES, s.range),
    by: pick(BYS, s.by),
    lookback: pick(LOOKBACKS, String(s.lookback ?? "")),
    view: s.view === "paths" ? "paths" : undefined,
    metric: pick(METRICS, s.metric),
    len: pick(LENGTHS, String(s.len ?? "")),
    direct: s.direct === "include" ? "include" : undefined,
    unattributed: String(s.unattributed) === "1" ? "1" : undefined,
    repeat: String(s.repeat) === "1" ? "1" : undefined,
    tests: s.tests === "include" ? "include" : undefined,
  };
  if (typeof s.goal === "string" && s.goal.length > 0 && s.goal.length <= 200) out.goal = s.goal;
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

export const Route = createFileRoute("/$org/$project/$env/attribution/explorer")({
  head: () => ({ meta: [{ title: `${t("mk.explorer")} · ${t("mk.attribution")} · Ket` }] }),
  validateSearch: parseExplorerSearch,
  component: ExplorerPage,
});

interface Cell {
  conversions: number;
  conversion_rate?: number | null;
  value: number;
  share: number | null;
}

interface CompareRow {
  key: string;
  label: string;
  channel?: string | null;
  source?: string | null;
  campaign?: string | null;
  visitors: number;
  influenced_visitors: number;
  influenced_conversions: number;
  models: Record<string, Cell>;
}

interface Base {
  goal: { key: string; name: string; kind: string };
  currency: string;
  timezone: string;
}

interface Compare extends Base {
  rows: CompareRow[];
  unattributed: { models: Record<string, Cell> } | null;
  totals: { conversions: number; value: number; visitors: number };
}

interface PathRow {
  steps: string[];
  length: number;
  conversions: number;
  value: number;
  median_seconds: number;
  share: number | null;
}

interface Paths extends Base {
  total_conversions: number;
  paths: PathRow[];
}

/** The Op input both views share. */
function explorerInput(s: ExplorerSearch, envId: string, timezone: string) {
  const days = Number.parseInt(s.range ?? "30d", 10);
  return {
    env_id: envId,
    date_range: { from: `-${days}d`, timezone },
    ...(s.goal
      ? {
          goal: s.goal.startsWith(GOAL_PREFIX)
            ? { kind: "saved", key: s.goal.slice(GOAL_PREFIX.length) }
            : { name: s.goal, event: s.goal },
        }
      : {}),
    lookback_days: Number(s.lookback ?? "30"),
    exclude_direct: s.direct !== "include",
    include_unattributed: s.unattributed === "1",
    repeat_conversions: s.repeat === "1",
    ...(s.tests === "include" ? { filter_test_accounts: false } : {}),
  };
}

const noGoals = (e: unknown) =>
  e instanceof ApiError && (e.details as { reason?: string } | undefined)?.reason === "no_goals";

function ExplorerPage() {
  const { org, project, env } = useScope();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const set = (patch: Partial<ExplorerSearch>) =>
    navigate({
      to: ".",
      search: ((s: ExplorerSearch) =>
        parseExplorerSearch({ ...s, ...patch } as Record<string, unknown>)) as never,
      replace: true,
    });
  const allowed = can(project, "insights:read");
  const paths = search.view === "paths";
  const input = explorerInput(search, env.id, project.timezone);
  const cmp = useOpQuery<Compare>(
    "attribution.compare",
    { ...input, group_by: search.by ?? "channel" },
    { enabled: allowed && !paths },
  );
  const pathBy = PATH_BYS.includes(search.by as never) ? search.by : "channel";
  const pq = useOpQuery<Paths>(
    "attribution.paths",
    { ...input, group_by: pathBy, ...(search.len ? { lengths: [Number(search.len)] } : {}) },
    { enabled: allowed && paths },
  );
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const q = paths ? pq : cmp;
  const facts = paths
    ? pq.data && t("mk.paths_totals", { n: formatNumber(pq.data.total_conversions) })
    : cmp.data &&
      t("mk.explorer_totals", {
        n: formatNumber(cmp.data.totals.conversions),
        v: money(cmp.data.totals.value, cmp.data.currency),
      });

  return (
    <Page>
      <PageHeader
        loading={q.isLoading}
        title={t("mk.attribution")}
        tabs={attributionTabs(base, can(project, "ad_spend:read"))}
        description={facts || undefined}
      />
      <Controls search={search} set={set} paths={paths} />
      {noGoals(q.error) ? (
        <EmptyState icon={<Target aria-hidden />} title={t("mk.pick_goal")} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : paths ? (
        <PathsView data={pq.data} loading={pq.isPending} search={search} set={set} />
      ) : (
        <ModelsView
          data={cmp.data}
          loading={cmp.isPending}
          metric={search.metric ?? "conversions"}
          by={search.by ?? "channel"}
          set={set}
        />
      )}
    </Page>
  );
}

function Controls({
  search,
  set,
  paths,
}: {
  search: ExplorerSearch;
  set: (p: Partial<ExplorerSearch>) => void;
  paths: boolean;
}) {
  const { project, env } = useScope();
  const vocab = useVocab(project, env);
  const settings = useOpQuery<SpendSettings>(
    "ad_spend_settings.get",
    { env_id: env.id },
    { enabled: can(project, "ad_spend:read") },
  );
  const goals = new Map<string, string>(
    (settings.data?.goals ?? []).flatMap((g) =>
      typeof g.key === "string"
        ? [[`${GOAL_PREFIX}${g.key}`, typeof g.name === "string" ? g.name : g.key] as const]
        : [],
    ),
  );
  const bys = paths ? PATH_BYS : BYS;
  const options: { key: keyof ExplorerSearch; label: MessageKey; on: boolean; value: string }[] = [
    {
      key: "direct",
      label: "mk.exclude_direct",
      on: search.direct !== "include",
      value: "include",
    },
    {
      key: "unattributed",
      label: "mk.include_unattributed",
      on: search.unattributed === "1",
      value: "1",
    },
    { key: "repeat", label: "mk.repeat_conversions", on: search.repeat === "1", value: "1" },
    {
      key: "tests",
      label: "mk.exclude_test_accounts",
      on: search.tests !== "include",
      value: "include",
    },
  ];
  // the options that differ from the defaults
  const changed = options.filter((o) => o.on !== (o.key === "direct" || o.key === "tests")).length;
  return (
    <div className="flex flex-wrap items-end gap-2">
      <Choice
        label={t("mk.range")}
        size="sm"
        value={search.range ?? "30d"}
        onChange={(v) => set({ range: v as ExplorerSearch["range"] })}
        options={RANGES.map((r) => ({ value: r, label: label("range", r) }))}
      />
      <SuggestField
        label={t("mk.goal")}
        hideLabel
        className="w-56"
        placeholder={t("mk.goal_placeholder")}
        value={search.goal ?? ""}
        items={[...goals.keys(), ...vocab.events]}
        icons={vocab.eventIcons}
        itemLabel={(i) => goals.get(i)}
        onChange={(v) => set({ goal: v || undefined })}
      />
      <Choice
        label={t("mk.group_by")}
        size="sm"
        value={bys.includes(search.by as never) ? (search.by as string) : "channel"}
        onChange={(v) => set({ by: v as ExplorerSearch["by"] })}
        options={bys.map((b) => ({ value: b, label: label("by", b) }))}
      />
      <Choice
        label={t("mk.lookback")}
        size="sm"
        value={search.lookback ?? "30"}
        onChange={(v) => set({ lookback: v as ExplorerSearch["lookback"] })}
        options={LOOKBACKS.map((d) => ({ value: d, label: label("lookback", d) }))}
      />
      <Popover>
        <PopoverTrigger render={<Button size="sm" variant="outline" />}>
          <SlidersHorizontal aria-hidden />
          {t("mk.explorer_options")}
          {changed > 0 && (
            <span className="text-muted-foreground tabular-nums">{formatNumber(changed)}</span>
          )}
        </PopoverTrigger>
        <PopoverPopup align="start" className="w-64">
          <div className="flex flex-col gap-3">
            {options.map((o) => (
              <Label key={o.key} className="flex items-center justify-between gap-3 font-normal">
                {t(o.label)}
                <Switch
                  checked={o.on}
                  onCheckedChange={(on) => {
                    // direct and tests are on by default: their URL value records the opt-out
                    const optOut = o.key === "direct" || o.key === "tests";
                    set({ [o.key]: on !== optOut ? o.value : undefined });
                  }}
                />
              </Label>
            ))}
          </div>
        </PopoverPopup>
      </Popover>
      <SegmentedControl
        size="sm"
        role="group"
        aria-label={t("mk.explorer_view")}
        className="ml-auto"
      >
        {(["models", "paths"] as const).map((v) => {
          const on = (v === "paths") === paths;
          return (
            <SegmentedControlItem
              key={v}
              aria-pressed={on}
              data-pressed={on ? "" : undefined}
              onClick={() => set({ view: v === "paths" ? "paths" : undefined })}
            >
              {t(`mk.view_${v}`)}
            </SegmentedControlItem>
          );
        })}
      </SegmentedControl>
    </div>
  );
}

const cellValue = (c: Cell | undefined, metric: Metric) =>
  c == null
    ? null
    : metric === "value"
      ? c.value
      : metric === "conversion_rate"
        ? (c.conversion_rate ?? null)
        : c.conversions;

function fmtMetric(v: number | null, metric: Metric, currency: string) {
  if (v == null) return "—";
  if (metric === "value") return money(v, currency);
  if (metric === "conversion_rate") return fmtRatio(v);
  return oneDecimal.format(v);
}

function ModelsView({
  data: r,
  loading,
  metric,
  by,
  set,
}: {
  data: Compare | undefined;
  loading: boolean;
  metric: Metric;
  by: string;
  set: (p: Partial<ExplorerSearch>) => void;
}) {
  const currency = r?.currency ?? "USD";
  const unattributed: CompareRow | null = r?.unattributed
    ? {
        key: "\u0000unattributed",
        label: t("mk.unattributed"),
        visitors: 0,
        influenced_visitors: 0,
        influenced_conversions: 0,
        models: r.unattributed.models,
      }
    : null;
  const rows = r ? [...r.rows, ...(unattributed ? [unattributed] : [])] : undefined;
  const name = (x: CompareRow) => (x.label === "(none)" ? t("mk.none_value") : x.label);
  const metricLabel = t(`mk.metric_${metric}`);
  const columns: Column<CompareRow>[] = [
    {
      id: "group",
      header: label("by", by),
      cell: (x) => (
        <span className={x === unattributed ? "text-muted-foreground" : "font-medium"}>
          {name(x)}
        </span>
      ),
      title: name,
    },
    ...MODELS.map(
      (m): Column<CompareRow> => ({
        id: m,
        header: label("model", m),
        numeric: true,
        cell: (x) => {
          const c = x.models[m];
          const v = cellValue(c, metric);
          return metric === "conversions" && c?.share != null ? (
            <TwoLine primary={fmtMetric(v, metric, currency)} secondary={fmtShare(c.share)} />
          ) : (
            fmtMetric(v, metric, currency)
          );
        },
      }),
    ),
    {
      id: "influenced",
      header: t("mk.influenced"),
      numeric: true,
      hideable: true,
      cell: (x) =>
        x === unattributed ? (
          "—"
        ) : (
          <TwoLine
            primary={formatNumber(x.influenced_conversions)}
            secondary={t("mk.influenced_visitors_n", { n: formatNumber(x.influenced_visitors) })}
          />
        ),
    },
    {
      id: "visitors",
      header: t("mk.visitors"),
      numeric: true,
      hideable: true,
      cell: (x) => (x === unattributed ? "—" : formatNumber(x.visitors)),
    },
  ];
  const chartRows = (r?.rows ?? []).slice(0, 8);
  const title = t("mk.metric_by_model", { metric: metricLabel });
  return (
    <>
      {loading && <ChartPanelSkeleton height={370} />}
      {r && chartRows.length > 0 && (
        <Panel className="p-4">
          <ChartFrame
            label={title}
            title={title}
            summary={t("mk.attr_summary", { n: chartRows.length })}
            table={() => (
              <DataTable
                caption={title}
                columns={["", ...MODELS.map((m) => label("model", m))]}
                rows={chartRows.map((x) => [
                  name(x),
                  ...MODELS.map((m) => fmtMetric(cellValue(x.models[m], metric), metric, currency)),
                ])}
              />
            )}
          >
            {(describedBy) => (
              <Bars
                label={title}
                describedBy={describedBy}
                categories={chartRows.map(name)}
                format={(n) => fmtMetric(n, metric, currency)}
                series={MODELS.map((m) => ({
                  label: label("model", m),
                  values: chartRows.map((x) => cellValue(x.models[m], metric)),
                }))}
              />
            )}
          </ChartFrame>
        </Panel>
      )}
      <DataGrid
        id="mk-attribution-explorer"
        label={t("mk.explorer")}
        columns={columns}
        rows={rows}
        rowKey={(x) => x.key}
        loading={loading}
        lines={2}
        toolbar={
          <SegmentedControl size="sm" role="group" aria-label={t("mk.metric")}>
            {METRICS.map((m) => (
              <SegmentedControlItem
                key={m}
                aria-pressed={m === metric}
                data-pressed={m === metric ? "" : undefined}
                onClick={() => set({ metric: m === "conversions" ? undefined : m })}
              >
                {t(`mk.metric_${m}`)}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>
        }
        empty={<EmptyState title={t("mk.no_conversions")} />}
      />
    </>
  );
}

// a path longer than 4 steps shows its first two, the count of the hidden ones and the last (the row title has all)
function PathSteps({ steps }: { steps: string[] }) {
  if (steps.length === 0)
    return <span className="text-muted-foreground">{t("mk.unattributed")}</span>;
  const shown =
    steps.length > 4
      ? [steps[0], steps[1], `+${formatNumber(steps.length - 3)}`, steps[steps.length - 1]]
      : steps;
  return (
    <span className="flex items-center gap-1 whitespace-nowrap">
      {shown.map((s, i) => (
        // steps repeat across a path (A → B → A): the position keys them
        // biome-ignore lint/suspicious/noArrayIndexKey: positional steps
        <span key={i} className="flex shrink-0 items-center gap-1">
          {i > 0 && <ChevronRight className="size-3 shrink-0 text-muted-foreground" aria-hidden />}
          <span
            className={
              steps.length > 4 && i === 2
                ? "text-meta text-muted-foreground tabular-nums"
                : "max-w-32 truncate rounded-sm bg-muted px-1.5 py-0.5 text-meta"
            }
          >
            {s === "" ? t("mk.none_value") : s}
          </span>
        </span>
      ))}
    </span>
  );
}

function PathsView({
  data: r,
  loading,
  search,
  set,
}: {
  data: Paths | undefined;
  loading: boolean;
  search: ExplorerSearch;
  set: (p: Partial<ExplorerSearch>) => void;
}) {
  const currency = r?.currency ?? "USD";
  const text = (p: PathRow) =>
    p.steps.length === 0
      ? t("mk.unattributed")
      : p.steps.map((s) => (s === "" ? t("mk.none_value") : s)).join(" → ");
  const columns: Column<PathRow>[] = [
    {
      id: "path",
      header: t("mk.path"),
      // the collapsed path (at most 4 steps) keeps its width: narrow screens scroll the grid instead
      className: "min-w-[28rem]",
      cell: (p) => <PathSteps steps={p.steps} />,
      title: text,
    },
    {
      id: "length",
      header: t("mk.path_length"),
      numeric: true,
      hideable: true,
      cell: (p) => formatNumber(p.length),
    },
    {
      id: "conversions",
      header: t("mk.conversions"),
      numeric: true,
      cell: (p) => formatNumber(p.conversions),
    },
    {
      id: "share",
      header: t("mk.share"),
      numeric: true,
      cell: (p) => fmtShare(p.share),
    },
    {
      id: "value",
      header: t("mk.value"),
      numeric: true,
      hideable: true,
      cell: (p) => money(p.value, currency),
    },
    {
      id: "median",
      header: t("mk.median_time"),
      numeric: true,
      hideable: true,
      cell: (p) => (p.length === 0 ? "—" : fmtSpan(p.median_seconds)),
    },
  ];
  return (
    <DataGrid
      id="mk-attribution-paths"
      label={t("mk.view_paths")}
      columns={columns}
      rows={r?.paths}
      rowKey={(p) => `${p.length}:${p.steps.join("\u0000")}`}
      loading={loading}
      toolbar={
        <SegmentedControl size="sm" role="group" aria-label={t("mk.path_lengths")}>
          {([undefined, ...LENGTHS] as const).map((l) => (
            <SegmentedControlItem
              key={l ?? "all"}
              aria-pressed={search.len === l}
              data-pressed={search.len === l ? "" : undefined}
              onClick={() => set({ len: l })}
            >
              {l === undefined ? t("mk.length_all") : l === "5" ? t("mk.length_5") : l}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
      }
      empty={<EmptyState title={t("mk.no_paths")} />}
    />
  );
}
