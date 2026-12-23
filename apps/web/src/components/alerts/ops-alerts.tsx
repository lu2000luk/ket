// Ops alerts (12 §4.4): the Rules / Incidents / Settings tabs shared by /alerts (env scope) and /admin/alerts (org
// scope, the instance rules). Rules: `alert_rules.list` with enable switches, mute, the rule sheet (metric from
// `alert_rules.metrics`, condition, filters, group-by, routes, a live preview from `alert_rules.test`). Incidents:
// `alert_incidents.list` with state / severity / source filters and the incident sheet (`?incident=`: labels,
// notifications, ack, resolve, test send). Settings: the scope's default routes and quiet hours.
import { Bell, BellOff, BellRing, ChartLine, Pencil, Plus, Siren, Trash2, X } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { TimeSeries } from "@/components/charts/time-series";
import { Choice, Confirm } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { FilterBar, useUrlFilter, useUrlSearch } from "@/components/filter-bar";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { HideWhenEmpty, PageHeader } from "@/components/page";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Picker, type PickerOption } from "@/components/ui/picker";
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
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  type AlertScope,
  cleanRoutes,
  conditionText,
  DAYS,
  formatValue,
  labelText,
  OPS,
  type OpsDelivery,
  type OpsIncident,
  type OpsMetric,
  type OpsRule,
  type OpsSettings,
  type Preview,
  type QuietHours,
  type Route,
  SEVERITIES,
  severityLabel,
  severityTone,
  stateTone,
  WINDOWS,
  windowLabel,
} from "@/lib/ops-alerts";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

export function OpsAlerts({ scope, writable }: { scope: AlertScope; writable: boolean }) {
  const [tab, setTab] = useUrlFilter("tab");
  const { search, set: setSearch } = useUrlSearch();
  // "Create alert" links (a node chart): `?new=<metric>&f.<filter>=<value>&name=` open a filled-in new rule once
  const [seed, setSeed] = useState(() => (writable ? seedOf(search) : null));
  const [editing, setEditing] = useState<OpsRule | "new" | null>(() => (seed ? "new" : null));
  const closeRule = () => {
    setEditing(null);
    if (!seed) return;
    setSeed(null);
    const clear: Record<string, undefined> = { new: undefined, name: undefined };
    for (const k of Object.keys(search)) if (k.startsWith("f.")) clear[k] = undefined;
    setSearch(clear);
  };
  const current = tab ?? "rules";
  return (
    <>
      <PageHeader
        title={t("oa.title")}
        actions={
          writable &&
          current === "rules" && (
            <HideWhenEmpty>
              <Button onClick={() => setEditing("new")}>
                <Plus aria-hidden />
                {t("oa.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <Tabs value={current} onValueChange={(v: string) => setTab(v === "rules" ? undefined : v)}>
        <TabsList>
          <TabsTab value="rules">{t("oa.tab_rules")}</TabsTab>
          <TabsTab value="incidents">{t("oa.tab_incidents")}</TabsTab>
          <TabsTab value="settings">{t("oa.tab_settings")}</TabsTab>
        </TabsList>
        <TabsPanel value="rules">
          <Rules scope={scope} writable={writable} onEdit={setEditing} />
        </TabsPanel>
        <TabsPanel value="incidents">
          <Incidents scope={scope} writable={writable} />
        </TabsPanel>
        <TabsPanel value="settings">
          <SettingsTab scope={scope} writable={writable} />
        </TabsPanel>
      </Tabs>
      <RuleSheet
        scope={scope}
        rule={editing}
        seed={seed ?? undefined}
        onOpenChange={(o) => !o && closeRule()}
      />
    </>
  );
}

// --- rules ---------------------------------------------------------------------------------------------------------

function useMetrics(orgId: string) {
  const q = useOpQuery<{ metrics: OpsMetric[] }>("alert_rules.metrics", { org_id: orgId });
  return new Map((q.data?.metrics ?? []).map((m) => [m.key ?? "", m]));
}

const MUTES = [60, 240, 1440, 10_080];
const muteLabel = (m: number) =>
  t("oa.mute_n", { n: m >= 1440 ? t("oa.window_h", { n: m / 60 }) : windowLabel(m * 60) });

function Rules({
  scope,
  writable,
  onEdit,
}: {
  scope: AlertScope;
  writable: boolean;
  onEdit: (r: OpsRule | "new") => void;
}) {
  const q = useOpPages<{ rules: OpsRule[]; next: string | null }>("alert_rules.list", {
    ...scope,
    limit: 100,
  });
  const metrics = useMetrics(scope.org_id);
  const [deleting, setDeleting] = useState<OpsRule | null>(null);
  const toggle = useOpMutation<OpsRule, AlertScope & { id: string; enabled: boolean }>(
    "alert_rules.update",
    { onError: (e) => toast.error(e) },
  );
  const mute = useOpMutation<OpsRule, AlertScope & { id: string; minutes: number }>(
    "alert_rules.mute",
    {
      onSuccess: (r) => toast.success(r.muted_until ? t("oa.muted") : t("oa.unmuted")),
      onError: (e) => toast.error(e),
    },
  );
  const del = useOpMutation<unknown>("alert_rules.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("oa.deleted"));
    },
    onError: (e) => toast.error(e),
  });
  const rows = q.data?.pages.flatMap((p) => p.rules);
  const muted = (r: OpsRule) => !!r.muted_until && new Date(r.muted_until).getTime() > Date.now();

  const columns: Column<OpsRule>[] = [
    {
      id: "name",
      header: t("oa.name"),
      title: (r) => `${r.name}\n${conditionText(r, metrics.get(r.metric ?? ""))}`,
      cell: (r) => (
        <TwoLine
          primary={
            <span className="flex min-w-0 items-center gap-1.5">
              <span className="truncate">{r.name}</span>
              {muted(r) && (
                <BellOff
                  aria-label={t("oa.muted_until", { at: formatDateTime(r.muted_until ?? "") })}
                  className="size-3.5 shrink-0 text-muted-foreground"
                />
              )}
            </span>
          }
          secondary={conditionText(r, metrics.get(r.metric ?? ""))}
        />
      ),
    },
    {
      id: "severity",
      header: t("oa.severity"),
      cell: (r) => (
        <StatusBadge plain tone={severityTone(r.severity)} label={severityLabel(r.severity)} />
      ),
    },
    {
      id: "routes",
      header: t("oa.routes"),
      className: "max-w-64",
      title: (r) => routesText(r.routes as Route[] | undefined),
      cell: (r) => (
        <span className={cn(!r.routes?.length && "text-muted-foreground")}>
          {routesText(r.routes as Route[] | undefined)}
        </span>
      ),
    },
    {
      id: "enabled",
      header: t("oa.enabled"),
      hideable: false,
      cell: (r) => {
        const pending = toggle.isPending && toggle.variables?.id === r.id;
        return (
          <Switch
            aria-label={t("oa.enable_named", { name: r.name ?? "" })}
            checked={pending ? !!toggle.variables?.enabled : !!r.enabled}
            disabled={!writable || pending}
            onCheckedChange={(enabled) => toggle.mutate({ ...scope, id: r.id ?? "", enabled })}
          />
        );
      },
    },
  ];

  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return (
    <>
      <DataGrid
        id="ops-alert-rules"
        label={t("oa.rules")}
        columns={columns}
        rows={rows}
        rowKey={(r) => r.id ?? ""}
        rowActions={
          writable
            ? (r) => [
                {
                  id: "open",
                  label: t("settings.edit"),
                  icon: <Pencil aria-hidden />,
                  onSelect: () => onEdit(r),
                },
                {
                  id: "mute",
                  label: t("oa.mute"),
                  icon: <BellOff aria-hidden />,
                  items: MUTES.map((m) => ({
                    id: `mute-${m}`,
                    label: muteLabel(m),
                    onSelect: () => mute.mutate({ ...scope, id: r.id ?? "", minutes: m }),
                  })),
                },
                muted(r) && {
                  id: "unmute",
                  label: t("oa.unmute"),
                  icon: <Bell aria-hidden />,
                  onSelect: () => mute.mutate({ ...scope, id: r.id ?? "", minutes: 0 }),
                },
                {
                  id: "delete",
                  label: t("oa.delete"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDeleting(r),
                },
              ]
            : undefined
        }
        rowActionsLabel={(r) => t("oa.actions_named", { name: r.name ?? "" })}
        loading={q.isPending}
        lines={2}
        controls={false}
        onOpen={writable ? (r) => onEdit(r) : undefined}
        paging={q}
        empty={
          <EmptyState
            firstRun
            icon={<BellRing aria-hidden />}
            title={t("oa.empty")}
            action={
              writable && (
                <Button size="sm" onClick={() => onEdit("new")}>
                  <Plus aria-hidden />
                  {t("oa.new")}
                </Button>
              )
            }
          />
        }
      />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("oa.delete_title", { name: deleting?.name ?? "" })}
        description={t("oa.delete_body")}
        action={t("oa.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ ...scope, id: deleting.id })}
      />
    </>
  );
}

const routesText = (routes?: Route[]) =>
  routes?.length ? routes.map((r) => r.integration).join(", ") : t("oa.default_routes_used");

// --- rule sheet ----------------------------------------------------------------------------------------------------

interface Draft {
  name: string;
  kind: "threshold" | "event";
  metric: string;
  aggregation: string;
  op: string;
  threshold: string;
  window_s: number;
  for_s: number;
  resolve_after: number;
  repeat_interval_s: number;
  no_data: string;
  filters: [string, string][];
  group_by: string[];
  severity: string;
  routes: Route[];
  enabled: boolean;
}

const filterText = (v: unknown) => (Array.isArray(v) ? v.join(", ") : String(v ?? ""));

function draftOf(r: OpsRule | null): Draft {
  return {
    name: r?.name ?? "",
    kind: (r?.kind as Draft["kind"]) ?? "threshold",
    metric: r?.metric ?? "script.error_rate",
    aggregation: r?.aggregation ?? "",
    op: r?.op ?? ">",
    threshold: r?.threshold == null ? "" : String(r.threshold),
    window_s: r?.window_s ?? 300,
    for_s: r?.for_s ?? 0,
    resolve_after: r?.resolve_after ?? 2,
    repeat_interval_s: r?.repeat_interval_s ?? 14_400,
    no_data: r?.no_data ?? "keep",
    filters: Object.entries(r?.filters ?? {}).map(([k, v]) => [k, filterText(v)]),
    group_by: r?.group_by ?? [],
    severity: r?.severity ?? "warning",
    routes: (r?.routes as Route[] | undefined) ?? [],
    enabled: r?.enabled ?? true,
  };
}

/** The metric over a custom event (`event` and `prop.<key>` filters, count / property aggregates / users / absence). */
const EVENT_METRIC = "event.custom";
/** Any KRM series (`metric` filter); the other KRM metrics read monitor state or health checks. */
const NODE_METRIC = "krm.metric";
const BUFFER_MEASURES = ["dropping", "oldest_age_s", "bytes"];

type KrmCatalog = { metrics?: string[]; labels?: { key?: string; values?: string[] }[] };

/** The KRM pickers (`alert_rules.metrics` with `krm` / `krm_metric`): metric names, label keys and their values. */
function useKrmCatalog(scope: AlertScope, typed: string, on: boolean) {
  // one catalog query once typing stops, not one per keystroke
  const metric = useDebounced(typed);
  const q = useOpQuery<{ krm?: KrmCatalog }>(
    "alert_rules.metrics",
    { ...scope, kind: "threshold", krm: true, ...(metric ? { krm_metric: metric } : {}) },
    { enabled: on },
  );
  const labels = new Map<string, string[]>();
  for (const l of q.data?.krm?.labels ?? []) if (l.key) labels.set(l.key, l.values ?? []);
  return { metrics: q.data?.krm?.metrics ?? [], labels };
}

const uniq = (xs: string[]) => [...new Set(xs)];
const EVENT_NUMERIC = ["sum", "avg", "min", "max", "p95"];
/** A PromQL instant query on a prometheus connector (12 §7.2): filters `connector` and `query`, kept whole. */
const PROM_METRIC = "connector_query";
const aggLabel = (a: string) =>
  a === "unique_users" ? t("oa.agg_unique_users") : a === "absence" ? t("oa.agg_absence") : a;

/** The `alert_rules.create` / `.update` / `.test` fields of a draft; a comma list filter is a list of values. */
export function ruleInput(d: Draft) {
  const filters = Object.fromEntries(
    d.filters
      .filter(([k, v]) => k && k !== "prop." && v.trim())
      // the aggregated property only counts for a numeric aggregation
      .filter(([k]) => k !== "property" || EVENT_NUMERIC.includes(d.aggregation))
      .map(([k, v]) => {
        // a custom event metric names one event (or glob) and one property
        if (d.metric === EVENT_METRIC && (k === "event" || k === "property")) return [k, v.trim()];
        if (d.metric === PROM_METRIC) return [k, v.trim()];
        const vs = v
          .split(",")
          .map((x) => x.trim())
          .filter(Boolean);
        return [k, vs.length === 1 ? vs[0] : vs];
      }),
  );
  const common = {
    name: d.name,
    kind: d.kind,
    metric: d.metric,
    filters,
    severity: d.severity,
    routes: cleanRoutes(d.routes),
    repeat_interval_s: d.repeat_interval_s,
    enabled: d.enabled,
  };
  if (d.kind === "event") return common;
  const absence = d.metric === EVENT_METRIC && d.aggregation === "absence";
  return {
    ...common,
    aggregation: d.aggregation || undefined,
    op: absence ? "<" : d.op,
    threshold: absence ? 1 : Number(d.threshold),
    window_s: d.window_s,
    for_s: d.for_s,
    resolve_after: d.resolve_after,
    no_data: d.no_data,
    group_by: d.group_by,
  };
}

/** The connector and PromQL of a `connector_query` rule; a project or env rule picks from the project's connectors. */
function PromQueryFields({
  scope,
  connector,
  query,
  onConnector,
  onQuery,
}: {
  scope: AlertScope;
  connector: string;
  query: string;
  onConnector: (v: string) => void;
  onQuery: (v: string) => void;
}) {
  const list = useOpQuery<{ connectors: { name: string; kind: string }[] }>(
    "connectors.list",
    { project_id: scope.project_id, limit: 200 },
    { enabled: !!scope.project_id },
  );
  const options: PickerOption[] = (list.data?.connectors ?? [])
    .filter((c) => c.kind === "prometheus")
    .map((c) => ({ value: c.name, label: c.name, icon: kindIcon("prometheus") }));
  return (
    <>
      <Field>
        <FieldLabel>{t("oa.connector")}</FieldLabel>
        {scope.project_id ? (
          <Picker
            label={t("oa.connector")}
            className="w-full"
            options={options}
            value={connector || null}
            onChange={(v) => onConnector(v ?? "")}
            empty={t("oa.no_prometheus")}
          />
        ) : (
          <Input
            required
            maxLength={63}
            value={connector}
            onChange={(e) => onConnector(e.target.value)}
          />
        )}
      </Field>
      <Field>
        <FieldLabel>{t("oa.promql")}</FieldLabel>
        <Textarea
          required
          rows={4}
          maxLength={4000}
          spellCheck={false}
          value={query}
          onChange={(e) => onQuery(e.target.value)}
          placeholder='sum by (service) (rate(http_requests_total{code=~"5.."}[5m]))'
          className="font-mono"
        />
        <FieldDescription>{t("oa.promql_help")}</FieldDescription>
      </Field>
    </>
  );
}

/** A new rule filled in from the URL (`new` = metric, `f.<key>` = filters, `name`), or null. */
function seedOf(search: Record<string, unknown>): Partial<Draft> | null {
  if (typeof search.new !== "string" || !search.new) return null;
  const filters = Object.entries(search)
    .filter(([k, v]) => k.startsWith("f.") && v != null && v !== "")
    .map(([k, v]): [string, string] => [k.slice(2), String(v)]);
  return {
    metric: search.new,
    filters,
    ...(typeof search.name === "string" ? { name: search.name } : {}),
  };
}

function RuleSheet({
  scope,
  rule,
  seed,
  onOpenChange,
}: {
  scope: AlertScope;
  rule: OpsRule | "new" | null;
  seed?: Partial<Draft>;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Sheet open={rule != null} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:44rem]">
        {rule != null && (
          <RuleForm
            key={rule === "new" ? "new" : rule.id}
            scope={scope}
            rule={rule === "new" ? null : rule}
            seed={rule === "new" ? seed : undefined}
            onDone={() => onOpenChange(false)}
          />
        )}
      </SheetPopup>
    </Sheet>
  );
}

function RuleForm({
  scope,
  rule,
  seed,
  onDone,
}: {
  scope: AlertScope;
  rule: OpsRule | null;
  seed?: Partial<Draft>;
  onDone: () => void;
}) {
  const [d, setD] = useState<Draft>(() => ({ ...draftOf(rule), ...seed }));
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setD((x) => ({ ...x, [k]: v }));
  const metricsQ = useOpQuery<{ metrics: OpsMetric[] }>("alert_rules.metrics", {
    org_id: scope.org_id,
  });
  const all = (metricsQ.data?.metrics ?? []).filter((m) =>
    !scope.project_id ? true : m.scope !== "instance",
  );
  const m = all.find((x) => x.key === d.metric);
  const opts = {
    onSuccess: () => {
      toast.success(t("oa.saved"));
      onDone();
    },
  };
  const create = useOpMutation<OpsRule>("alert_rules.create", opts);
  const update = useOpMutation<OpsRule>("alert_rules.update", opts);
  const save = rule ? update : create;

  function pickMetric(key: string) {
    const next = all.find((x) => x.key === key);
    setD((x) => ({
      ...x,
      metric: key,
      kind: (next?.kind as Draft["kind"]) ?? "threshold",
      aggregation: next?.default ?? next?.aggregations?.[0] ?? "",
      filters: x.filters.filter(([k]) => next?.filters?.includes(k)),
      group_by: x.group_by.filter((g) => next?.group_by?.includes(g)),
      name: x.name || next?.title || "",
      // a node metric that stops on a reachable monitor fires; leaving it goes back to the plain default
      no_data: key === NODE_METRIC ? "alert" : x.metric === NODE_METRIC ? "keep" : x.no_data,
    }));
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    const input = { ...scope, ...ruleInput(d) };
    if (rule) update.mutate({ ...input, id: rule.id });
    else create.mutate(input);
  }

  const metricOptions: PickerOption[] = all.map((x) => ({
    value: x.key ?? "",
    label: x.title ?? x.key ?? "",
    hint: x.key,
    group: t(`oa.source_${x.source}` as MessageKey),
  }));
  const threshold = d.kind === "threshold";
  const custom = d.metric === EVENT_METRIC;
  const prom = d.metric === PROM_METRIC;
  const agg = d.aggregation || (m?.default ?? "");
  const absence = custom && agg === "absence";
  const filter = (k: string) => d.filters.find(([x]) => x === k)?.[1] ?? "";
  const setFilter = (k: string, v: string) =>
    set("filters", [...d.filters.filter(([x]) => x !== k), [k, v]]);
  const props = d.filters.filter(([k]) => k.startsWith("prop."));
  const anyLabel = !!m?.any_label;
  const node = d.metric === NODE_METRIC;
  const krm = useKrmCatalog(
    scope,
    node ? filter("metric").trim() : d.metric === "krm.check" ? "krm.check.up" : "",
    anyLabel,
  );
  const labelKeys = [...krm.labels.keys()];
  const filterKeys = anyLabel
    ? uniq([...(m?.filters ?? []).filter((k) => !(node && k === "metric")), ...labelKeys])
    : (m?.filters ?? []);
  const groupKeys = anyLabel ? uniq([...(m?.group_by ?? []), ...labelKeys]) : (m?.group_by ?? []);
  const suggest = new Map(krm.labels);
  if (d.metric === "krm.buffer") suggest.set("measure", BUFFER_MEASURES);
  const listed = node ? d.filters.filter(([k]) => k !== "metric") : d.filters;

  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{rule ? t("oa.edit") : t("oa.new")}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-5">
        <Field>
          <FieldLabel>{t("oa.name")}</FieldLabel>
          <Input
            required
            maxLength={200}
            value={d.name}
            onChange={(e) => set("name", e.target.value)}
          />
        </Field>
        <Field>
          <FieldLabel>{t("oa.metric")}</FieldLabel>
          <Picker
            label={t("oa.metric")}
            className="w-full"
            options={metricOptions}
            value={d.metric}
            onChange={(v) => v && pickMetric(v)}
          />
          {m?.description && <FieldDescription>{m.description}</FieldDescription>}
        </Field>
        {d.metric && metricsQ.isPending ? (
          // what the rule asks for depends on its metric
          <ListSkeleton rows={8} />
        ) : (
          <>
            {node && (
              <Field>
                <FieldLabel>{t("oa.krm_metric")}</FieldLabel>
                <Input
                  required
                  maxLength={200}
                  list="krm-metric-names"
                  placeholder="system.cpu.utilization"
                  value={filter("metric")}
                  onChange={(e) => setFilter("metric", e.target.value)}
                />
                <datalist id="krm-metric-names">
                  {krm.metrics.map((n) => (
                    <option key={n} value={n} />
                  ))}
                </datalist>
              </Field>
            )}
            {threshold && (
              // biome-ignore lint/a11y/useSemanticElements: a labelled row of inputs
              <div
                role="group"
                aria-label={t("oa.condition")}
                className="flex flex-wrap items-end gap-2"
              >
                {(m?.aggregations?.length ?? 0) > 1 && (
                  <Field className={custom ? "w-36" : "w-28"}>
                    <FieldLabel>{t("oa.aggregation")}</FieldLabel>
                    <Choice
                      label={t("oa.aggregation")}
                      value={agg}
                      className="w-full min-w-0"
                      options={(m?.aggregations ?? []).map((a) => ({
                        value: a,
                        label: aggLabel(a),
                      }))}
                      onChange={(v) => set("aggregation", v)}
                    />
                  </Field>
                )}
                {!absence && (
                  <>
                    <Field className="w-20">
                      <FieldLabel>{t("oa.op")}</FieldLabel>
                      <Choice
                        label={t("oa.op")}
                        value={d.op}
                        className="w-full min-w-0"
                        options={OPS.map((o) => ({ value: o, label: o }))}
                        onChange={(v) => set("op", v)}
                      />
                    </Field>
                    <Field className="w-36">
                      <FieldLabel>
                        {t("oa.threshold")}
                        {m?.unit && m.unit !== "count" && (
                          <span className="font-normal text-muted-foreground">
                            {" "}
                            ({m.unit === "ratio" ? "0–1" : m.unit})
                          </span>
                        )}
                      </FieldLabel>
                      <Input
                        required
                        type="number"
                        step="any"
                        value={d.threshold}
                        onChange={(e) => set("threshold", e.target.value)}
                      />
                    </Field>
                  </>
                )}
                {/* a PromQL query carries its own range ([5m]); the rule's window does not apply */}
                {!prom && (
                  <Field className="w-28">
                    <FieldLabel>{absence ? t("oa.absence_window") : t("oa.window")}</FieldLabel>
                    <Choice
                      label={t("oa.window")}
                      value={String(d.window_s)}
                      className="w-full min-w-0"
                      options={WINDOWS.concat(WINDOWS.includes(d.window_s) ? [] : [d.window_s]).map(
                        (w) => ({ value: String(w), label: windowLabel(w) }),
                      )}
                      onChange={(v) => set("window_s", Number(v))}
                    />
                  </Field>
                )}
              </div>
            )}
            {custom && (
              <div className="flex flex-wrap items-end gap-2">
                <Field className="min-w-48 flex-1">
                  <FieldLabel>{t("oa.event")}</FieldLabel>
                  <Input
                    required
                    maxLength={200}
                    placeholder={t("oa.event_hint")}
                    value={filter("event")}
                    onChange={(e) => setFilter("event", e.target.value)}
                  />
                </Field>
                {EVENT_NUMERIC.includes(agg) && (
                  <Field className="w-48">
                    <FieldLabel>{t("oa.event_property")}</FieldLabel>
                    <Input
                      required
                      maxLength={200}
                      placeholder={t("oa.event_property_hint")}
                      value={filter("property")}
                      onChange={(e) => setFilter("property", e.target.value)}
                    />
                  </Field>
                )}
              </div>
            )}
            {custom && (
              <PropFiltersEditor
                value={props}
                onChange={(v) =>
                  set("filters", [...d.filters.filter(([k]) => !k.startsWith("prop.")), ...v])
                }
              />
            )}
            {prom && (
              <PromQueryFields
                scope={scope}
                connector={filter("connector")}
                query={filter("query")}
                onConnector={(v) => setFilter("connector", v)}
                onQuery={(v) => setFilter("query", v)}
              />
            )}
            {!custom && !prom && filterKeys.length > 0 && (
              <FiltersEditor
                keys={filterKeys}
                suggest={suggest}
                value={listed}
                onChange={(v) =>
                  set("filters", node ? [...d.filters.filter(([k]) => k === "metric"), ...v] : v)
                }
              />
            )}
            {threshold && groupKeys.length > 0 && (
              <Field>
                <FieldLabel>{t("oa.group_by")}</FieldLabel>
                <Picker
                  multiple
                  chips
                  label={t("oa.group_by")}
                  className="w-full"
                  placeholder={t("oa.group_by_none")}
                  options={groupKeys.map((g) => ({ value: g, label: g }))}
                  value={d.group_by}
                  onChange={(v) => set("group_by", v)}
                />
              </Field>
            )}
            {threshold && <RulePreview scope={scope} rule={rule} draft={d} metric={m} />}
            <Field className="w-40">
              <FieldLabel>{t("oa.severity")}</FieldLabel>
              <Choice
                label={t("oa.severity")}
                value={d.severity}
                className="w-full"
                options={SEVERITIES.map((s) => ({ value: s, label: severityLabel(s) }))}
                onChange={(v) => set("severity", v)}
              />
            </Field>
            <RoutesEditor
              scope={scope}
              label={t("oa.routes")}
              hint={t("oa.routes_default_hint")}
              value={d.routes}
              onChange={(v) => set("routes", v)}
            />
            <OptionalFields>
              {threshold && (
                <OptionalField label={t("oa.for")} set={d.for_s > 0}>
                  <Field className="w-40">
                    <FieldLabel>{t("oa.for")}</FieldLabel>
                    <Choice
                      label={t("oa.for")}
                      value={String(d.for_s)}
                      className="w-full"
                      options={[0, 60, 120, 300, 600, 900, 1800, 3600].map((s) => ({
                        value: String(s),
                        label: s === 0 ? t("oa.qh_off") : windowLabel(s),
                      }))}
                      onChange={(v) => set("for_s", Number(v))}
                    />
                    <FieldDescription>{t("oa.for_help")}</FieldDescription>
                  </Field>
                </OptionalField>
              )}
              {threshold && (
                <OptionalField label={t("oa.resolve_after")} set={d.resolve_after !== 2}>
                  <Field className="w-40">
                    <FieldLabel>{t("oa.resolve_after")}</FieldLabel>
                    <Input
                      type="number"
                      min={1}
                      max={60}
                      value={String(d.resolve_after)}
                      onChange={(e) => set("resolve_after", Number(e.target.value))}
                    />
                  </Field>
                </OptionalField>
              )}
              <OptionalField label={t("oa.repeat")} set={d.repeat_interval_s !== 14_400}>
                <Field className="w-40">
                  <FieldLabel>{t("oa.repeat")}</FieldLabel>
                  <Choice
                    label={t("oa.repeat")}
                    value={String(d.repeat_interval_s)}
                    className="w-full"
                    options={[0, 900, 3600, 14_400, 86_400].map((s) => ({
                      value: String(s),
                      label: s === 0 ? t("oa.repeat_never") : windowLabel(s),
                    }))}
                    onChange={(v) => set("repeat_interval_s", Number(v))}
                  />
                </Field>
              </OptionalField>
              {threshold && (
                <OptionalField label={t("oa.no_data")} set={d.no_data !== "keep"}>
                  <Field className="w-44">
                    <FieldLabel>{t("oa.no_data")}</FieldLabel>
                    <Choice
                      label={t("oa.no_data")}
                      value={d.no_data}
                      className="w-full"
                      options={["keep", "ok", "alert"].map((v) => ({
                        value: v,
                        label: t(`oa.no_data_${v}` as MessageKey),
                      }))}
                      onChange={(v) => set("no_data", v)}
                    />
                  </Field>
                </OptionalField>
              )}
            </OptionalFields>
            <Label className="flex h-8 items-center gap-2">
              <Switch checked={d.enabled} onCheckedChange={(v) => set("enabled", v)} />
              {t("oa.enabled")}
            </Label>
            {save.error != null && <ErrorFix error={save.error} className="text-sm" />}
          </>
        )}
      </SheetBody>
      <SheetFooter>
        <SheetClose render={<Button variant="outline" />}>{t("common.cancel")}</SheetClose>
        <Button type="submit" loading={save.isPending}>
          {t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

/** `prop.<key>` filters of a custom event metric: any property key, a value or glob each. */
function PropFiltersEditor({
  value,
  onChange,
}: {
  value: [string, string][];
  onChange: (v: [string, string][]) => void;
}) {
  const at = (i: number, p: [string, string]) => onChange(value.map((x, j) => (j === i ? p : x)));
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-1 font-medium text-sm">{t("oa.prop_filters")}</legend>
      {value.map(([k, v], i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional while their key is typed
        // biome-ignore lint/a11y/useSemanticElements: a labelled row of inputs
        <div key={i} role="group" aria-label={k} className="flex items-center gap-2">
          <Input
            aria-label={t("oa.prop_key")}
            className="w-40"
            value={k.slice(5)}
            onChange={(e) => at(i, [`prop.${e.target.value}`, v])}
          />
          <Input
            aria-label={t("oa.filter_value")}
            className="min-w-0 flex-1"
            placeholder={t("oa.filter_hint")}
            value={v}
            onChange={(e) => at(i, [k, e.target.value])}
          />
          <Button
            type="button"
            variant="ghost"
            size="icon-sm"
            aria-label={t("oa.remove", { what: k })}
            onClick={() => onChange(value.filter((_, j) => j !== i))}
          >
            <X aria-hidden />
          </Button>
        </div>
      ))}
      <div>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          onClick={() => onChange([...value, ["prop.", ""]])}
        >
          <Plus aria-hidden />
          {t("oa.add_filter")}
        </Button>
      </div>
    </fieldset>
  );
}

function FiltersEditor({
  keys,
  suggest,
  value,
  onChange,
}: {
  keys: string[];
  /** known values per key (KRM labels), offered while typing */
  suggest?: Map<string, string[]>;
  value: [string, string][];
  onChange: (v: [string, string][]) => void;
}) {
  const free = keys.filter((k) => !value.some(([x]) => x === k));
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-1 font-medium text-sm">{t("oa.filters")}</legend>
      {value.map(([k, v], i) => (
        // biome-ignore lint/a11y/useSemanticElements: a labelled row of inputs
        <div key={k} role="group" aria-label={k} className="flex items-center gap-2">
          <Choice
            label={t("oa.filter_key")}
            value={k}
            className="w-40"
            options={[k, ...free].map((x) => ({ value: x, label: x }))}
            onChange={(nk) => onChange(value.map((p, j) => (j === i ? [nk, p[1]] : p)))}
          />
          <Input
            aria-label={t("oa.filter_value")}
            className="min-w-0 flex-1"
            placeholder={t("oa.filter_hint")}
            list={suggest?.get(k)?.length ? `oa-filter-${i}` : undefined}
            value={v}
            onChange={(e) => onChange(value.map((p, j) => (j === i ? [p[0], e.target.value] : p)))}
          />
          {!!suggest?.get(k)?.length && (
            <datalist id={`oa-filter-${i}`}>
              {suggest.get(k)?.map((x) => (
                <option key={x} value={x} />
              ))}
            </datalist>
          )}
          <Button
            type="button"
            variant="ghost"
            size="icon-sm"
            aria-label={t("oa.remove", { what: k })}
            onClick={() => onChange(value.filter((_, j) => j !== i))}
          >
            <X aria-hidden />
          </Button>
        </div>
      ))}
      {free.length > 0 && (
        <div>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={() => onChange([...value, [free[0], ""]])}
          >
            <Plus aria-hidden />
            {t("oa.add_filter")}
          </Button>
        </div>
      )}
    </fieldset>
  );
}

/** The draft evaluated now plus 12 earlier windows (`alert_rules.test`), on demand. */
function RulePreview({
  scope,
  rule,
  draft,
  metric,
}: {
  scope: AlertScope;
  rule: OpsRule | null;
  draft: Draft;
  metric?: OpsMetric;
}) {
  const api = useApi();
  const [out, setOut] = useState<Preview | null>(null);
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function run() {
    setBusy(true);
    setError(null);
    try {
      const input = { ...scope, ...ruleInput(draft), name: draft.name || "preview", points: 12 };
      setOut(await api.op<Preview>("alert_rules.test", rule ? { ...input, id: rule.id } : input));
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }

  const series = out?.series ?? [];
  const keys = [
    ...new Set(series.flatMap((p) => (p.groups ?? []).map((g) => labelText(g.labels)))),
  ].slice(0, 5);
  const cols = {
    xs: series.map((p) => Math.round(new Date(p.at ?? 0).getTime() / 1000)),
    ys: keys.map((k) =>
      series.map((p) => (p.groups ?? []).find((g) => labelText(g.labels) === k)?.value ?? null),
    ),
    labels: keys.map((k) => k || (metric?.title ?? draft.metric)),
  };

  return (
    <section aria-label={t("oa.preview")} className="flex flex-col gap-3">
      <div>
        <Button type="button" size="sm" variant="outline" loading={busy} onClick={() => void run()}>
          <ChartLine aria-hidden />
          {t("oa.preview")}
        </Button>
      </div>
      {error != null && <ErrorFix error={error} className="text-sm" />}
      {out &&
        (keys.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("oa.preview_none")}</p>
        ) : (
          <>
            <TimeSeries
              cols={cols}
              height={160}
              label={t("oa.preview_label", { metric: metric?.title ?? draft.metric })}
              format={(n) => formatValue(n, metric?.unit)}
              threshold={
                draft.kind === "threshold" && draft.threshold.trim() !== ""
                  ? Number(draft.threshold)
                  : undefined
              }
            />
            <ul className="flex flex-col gap-1">
              {(out.groups ?? []).map((g) => (
                <li key={labelText(g.labels)} className="flex items-center gap-2 text-sm">
                  <span className="min-w-0 flex-1 truncate">
                    {labelText(g.labels) || (metric?.title ?? draft.metric)}
                  </span>
                  <span className="tabular-nums">{formatValue(g.value, metric?.unit)}</span>
                  <StatusBadge
                    tone={
                      g.state === "firing" ? "error" : g.state === "pending" ? "warning" : "success"
                    }
                    label={t(`oa.would_${g.state ?? "ok"}` as MessageKey)}
                  />
                </li>
              ))}
            </ul>
          </>
        ))}
    </section>
  );
}

// --- routes and quiet hours ----------------------------------------------------------------------------------------

function useChannels(scope: AlertScope) {
  const q = useOpQuery<{ integrations: { name?: string; kind?: string }[] }>("integrations.list", {
    ...scope,
    capability: "notification_channel",
    limit: 200,
  });
  return q;
}

function RoutesEditor({
  scope,
  label,
  hint,
  value,
  onChange,
}: {
  scope: AlertScope;
  label: string;
  hint?: string;
  value: Route[];
  onChange: (v: Route[]) => void;
}) {
  const channels = useChannels(scope);
  const installed = channels.data?.integrations ?? [];
  const setAt = (i: number, r: Route) => onChange(value.map((x, j) => (j === i ? r : x)));
  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="mb-1 font-medium text-sm">{label}</legend>
      {value.length === 0 && hint && <p className="text-muted-foreground text-sm">{hint}</p>}
      {value.map((r, i) => {
        const name = t("oa.route_n", { n: i + 1 });
        const options: PickerOption[] = installed.map((x) => ({
          value: x.name ?? "",
          label: x.name ?? "",
          hint: x.kind,
          icon: kindIcon(x.kind ?? ""),
        }));
        if (r.integration && !installed.some((x) => x.name === r.integration))
          options.push({
            value: r.integration,
            label: r.integration,
            hint: channels.data ? t("oa.integration_missing") : undefined,
          });
        return (
          // biome-ignore lint/a11y/useSemanticElements: a labelled group of inputs
          <div
            // biome-ignore lint/suspicious/noArrayIndexKey: routes are positional and edited in place
            key={i}
            role="group"
            aria-label={name}
            className="flex flex-col gap-3 rounded-xl border p-3"
          >
            <div className="flex flex-wrap items-end gap-2">
              <Field className="min-w-48 flex-1">
                <FieldLabel>{t("oa.integration")}</FieldLabel>
                <Picker
                  label={t("oa.integration")}
                  className="w-full"
                  placeholder={t("oa.integration_pick")}
                  empty={t("oa.integration_empty")}
                  options={options}
                  value={r.integration || null}
                  onChange={(v) => setAt(i, { ...r, integration: v ?? "" })}
                />
              </Field>
              <Field className="w-36">
                <FieldLabel>{t("oa.min_severity")}</FieldLabel>
                <Choice
                  label={t("oa.min_severity")}
                  value={r.min_severity ?? "warning"}
                  className="w-full min-w-0"
                  options={SEVERITIES.map((s) => ({ value: s, label: severityLabel(s) }))}
                  onChange={(v) => setAt(i, { ...r, min_severity: v })}
                />
              </Field>
              <Field className="w-36">
                <FieldLabel>{t("oa.notify_resolved")}</FieldLabel>
                <Choice
                  label={t("oa.notify_resolved")}
                  value={r.notify_resolved == null ? "auto" : r.notify_resolved ? "on" : "off"}
                  className="w-full min-w-0"
                  options={["auto", "on", "off"].map((v) => ({
                    value: v,
                    label: t(`oa.notify_resolved_${v}` as MessageKey),
                  }))}
                  onChange={(v) =>
                    setAt(i, { ...r, notify_resolved: v === "auto" ? null : v === "on" })
                  }
                />
              </Field>
              <Button
                type="button"
                variant="ghost"
                size="icon-sm"
                className="mb-0.5"
                aria-label={t("oa.remove", { what: name })}
                onClick={() => onChange(value.filter((_, j) => j !== i))}
              >
                <X aria-hidden />
              </Button>
            </div>
            <OptionalFields>
              <OptionalField
                label={t("oa.quiet_route")}
                set={!!r.quiet_hours}
                onOpen={() => setAt(i, { ...r, quiet_hours: r.quiet_hours ?? defaultQuiet() })}
              >
                <QuietHoursEditor
                  value={r.quiet_hours ?? null}
                  onChange={(qh) => setAt(i, { ...r, quiet_hours: qh })}
                />
              </OptionalField>
            </OptionalFields>
          </div>
        );
      })}
      {value.length < 10 && (
        <div>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={() => onChange([...value, { integration: "" }])}
          >
            <Plus aria-hidden />
            {t("oa.add_route")}
          </Button>
        </div>
      )}
    </fieldset>
  );
}

const browserZone = () => {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "Etc/UTC";
  } catch {
    return "Etc/UTC";
  }
};

let zoneList: string[] | null = null;
/** The IANA zones the browser knows (plus the saved one, so an older value still shows). */
function zoneOptions(current?: string | null): PickerOption[] {
  if (!zoneList) {
    try {
      zoneList = ["Etc/UTC", ...Intl.supportedValuesOf("timeZone").filter((z) => z !== "Etc/UTC")];
    } catch {
      zoneList = ["Etc/UTC"];
    }
  }
  const zs = current && !zoneList.includes(current) ? [current, ...zoneList] : zoneList;
  return zs.map((z) => ({ value: z, label: z }));
}

const defaultQuiet = (): QuietHours => ({
  from: "22:00",
  to: "07:00",
  tz: browserZone(),
  days: [...DAYS],
  mode: "suppress",
  except_severity: ["critical"],
});

function QuietHoursEditor({
  value,
  onChange,
  removable = true,
}: {
  value: QuietHours | null;
  onChange: (qh: QuietHours | null) => void;
  removable?: boolean;
}) {
  if (!value) return null;
  const set = <K extends keyof QuietHours>(k: K, v: QuietHours[K]) =>
    onChange({ ...value, [k]: v });
  const days = value.days ?? [...DAYS];
  return (
    // biome-ignore lint/a11y/useSemanticElements: a labelled group of inputs
    <div role="group" aria-label={t("oa.quiet_hours")} className="flex w-full flex-col gap-3">
      <div className="flex flex-wrap items-end gap-2">
        <Field className="w-28">
          <FieldLabel>{t("oa.qh_from")}</FieldLabel>
          <Input
            type="time"
            required
            value={value.from}
            onChange={(e) => set("from", e.target.value)}
          />
        </Field>
        <Field className="w-28">
          <FieldLabel>{t("oa.qh_to")}</FieldLabel>
          <Input
            type="time"
            required
            value={value.to}
            onChange={(e) => set("to", e.target.value)}
          />
        </Field>
        <Field className="min-w-40 flex-1">
          <FieldLabel>{t("oa.qh_tz")}</FieldLabel>
          <Picker
            label={t("oa.qh_tz")}
            className="w-full"
            options={zoneOptions(value.tz)}
            value={value.tz ?? "Etc/UTC"}
            onChange={(v) => v && set("tz", v)}
          />
        </Field>
        {removable && (
          <Button
            type="button"
            variant="ghost"
            size="icon-sm"
            className="mb-0.5"
            aria-label={t("oa.remove", { what: t("oa.quiet_hours") })}
            onClick={() => onChange(null)}
          >
            <X aria-hidden />
          </Button>
        )}
      </div>
      {/* biome-ignore lint/a11y/useSemanticElements: a labelled set of toggles */}
      <div role="group" aria-label={t("oa.qh_days")} className="flex flex-wrap gap-1">
        {DAYS.map((day) => {
          const on = days.includes(day);
          return (
            <Button
              key={day}
              type="button"
              size="xs"
              variant={on ? "secondary" : "ghost"}
              aria-pressed={on}
              onClick={() =>
                set(
                  "days",
                  on
                    ? days.filter((x) => x !== day)
                    : DAYS.filter((x) => x === day || days.includes(x)),
                )
              }
            >
              {t(`oa.day_${day}` as MessageKey)}
            </Button>
          );
        })}
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <Field className="w-52">
          <FieldLabel>{t("oa.qh_mode")}</FieldLabel>
          <Choice
            label={t("oa.qh_mode")}
            value={value.mode ?? "suppress"}
            className="w-full"
            options={[
              { value: "suppress", label: t("oa.qh_suppress") },
              { value: "defer", label: t("oa.qh_defer") },
            ]}
            onChange={(v) => set("mode", v as QuietHours["mode"])}
          />
        </Field>
        <Field className="min-w-48 flex-1">
          <FieldLabel>{t("oa.qh_except")}</FieldLabel>
          <Picker
            multiple
            chips
            label={t("oa.qh_except")}
            className="w-full"
            options={SEVERITIES.map((s) => ({ value: s, label: severityLabel(s) }))}
            value={value.except_severity ?? ["critical"]}
            onChange={(v) => set("except_severity", v)}
          />
        </Field>
      </div>
    </div>
  );
}

// --- settings ------------------------------------------------------------------------------------------------------

function SettingsTab({ scope, writable }: { scope: AlertScope; writable: boolean }) {
  const q = useOpQuery<OpsSettings>("alert_settings.get", { ...scope });
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return null;
  return (
    <SettingsForm
      key={q.data.updated_at ?? "new"}
      scope={scope}
      writable={writable}
      initial={q.data}
    />
  );
}

function SettingsForm({
  scope,
  writable,
  initial,
}: {
  scope: AlertScope;
  writable: boolean;
  initial: OpsSettings;
}) {
  const [routes, setRoutes] = useState<Route[]>((initial.default_routes as Route[]) ?? []);
  const [qh, setQh] = useState<QuietHours | null>((initial.quiet_hours as QuietHours) ?? null);
  const save = useOpMutation<OpsSettings>("alert_settings.update", {
    onSuccess: () => toast.success(t("oa.settings_saved")),
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate({
      ...scope,
      default_routes: cleanRoutes(routes),
      ...(qh ? { quiet_hours: qh } : { clear_quiet_hours: true }),
    });
  }

  return (
    <form onSubmit={submit} className="flex max-w-3xl flex-col gap-6">
      <fieldset disabled={!writable} className="flex flex-col gap-6">
        <RoutesEditor
          scope={scope}
          label={t("oa.default_routes")}
          hint={t("oa.default_routes_hint")}
          value={routes}
          onChange={setRoutes}
        />
        <section className="flex flex-col gap-2">
          <div className="flex items-center gap-2">
            <h3 className="font-medium text-sm">{t("oa.quiet_hours")}</h3>
            <Switch
              aria-label={t("oa.quiet_hours")}
              checked={!!qh}
              onCheckedChange={(on) => setQh(on ? (qh ?? defaultQuiet()) : null)}
            />
          </div>
          {qh && <QuietHoursEditor value={qh} onChange={setQh} removable={false} />}
        </section>
      </fieldset>
      {save.error != null && <ErrorFix error={save.error} className="text-sm" />}
      {writable && (
        <div>
          <Button type="submit" loading={save.isPending}>
            {t("common.save")}
          </Button>
        </div>
      )}
    </form>
  );
}

// --- incidents -----------------------------------------------------------------------------------------------------

const SOURCES = [
  "ket_rule",
  "crash_rule",
  "grafana",
  "alertmanager",
  "uptime_kuma",
  "cap",
  "sentry",
  "ket_peer",
];

function Incidents({ scope, writable }: { scope: AlertScope; writable: boolean }) {
  const [state] = useUrlFilter("state");
  const [severity] = useUrlFilter("severity");
  const [source] = useUrlFilter("source");
  const [open, setOpen] = useUrlFilter("incident");
  const q = useOpPages<{ incidents: OpsIncident[]; next: string | null }>("alert_incidents.list", {
    ...scope,
    state,
    severity,
    source,
    limit: 50,
  });
  const rows = q.data?.pages.flatMap((p) => p.incidents);
  const columns: Column<OpsIncident>[] = [
    {
      id: "title",
      header: t("oa.incident"),
      title: (i) => [i.title, i.summary].filter(Boolean).join("\n"),
      cell: (i) => <TwoLine primary={i.title} secondary={i.summary ?? labelText(i.labels)} />,
    },
    {
      id: "state",
      header: t("oa.state"),
      cell: (i) => <IncidentState i={i} />,
    },
    {
      id: "severity",
      header: t("oa.severity"),
      cell: (i) => (
        <StatusBadge plain tone={severityTone(i.severity)} label={severityLabel(i.severity)} />
      ),
    },
    {
      id: "source",
      header: t("oa.source"),
      defaultHidden: true,
      cell: (i) => t(`oa.source_${i.source}` as MessageKey),
    },
    {
      id: "started",
      header: t("oa.started"),
      cell: (i) => <Ago iso={i.started_at} />,
    },
  ];
  return (
    <div className="flex flex-col gap-3">
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="ops-alert-incidents"
          label={t("oa.incidents")}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "state",
                  label: t("oa.state"),
                  options: ["firing", "pending", "resolved"].map((s) => ({
                    value: s,
                    label: t(`oa.state_${s}` as MessageKey),
                  })),
                },
                {
                  key: "severity",
                  label: t("oa.severity"),
                  options: SEVERITIES.map((s) => ({ value: s, label: severityLabel(s) })),
                },
                {
                  key: "source",
                  label: t("oa.source"),
                  options: SOURCES.map((s) => ({
                    value: s,
                    label: t(`oa.source_${s}` as MessageKey),
                  })),
                },
              ]}
            />
          }
          columns={columns}
          rows={rows}
          rowKey={(i) => i.id ?? ""}
          loading={q.isPending}
          lines={2}
          onOpen={(i) => setOpen(i.id)}
          paging={q}
          empty={<EmptyState icon={<Siren aria-hidden />} title={t("oa.no_incidents")} />}
        />
      )}
      <IncidentSheet
        scope={scope}
        id={open ?? null}
        writable={writable}
        onOpenChange={(o) => !o && setOpen(undefined)}
      />
    </div>
  );
}

function IncidentState({ i }: { i: OpsIncident }) {
  return (
    <span className="flex items-center gap-1.5">
      <StatusBadge
        tone={stateTone(i)}
        label={
          i.acked_at && i.state === "firing"
            ? t("oa.acked")
            : t(`oa.state_${i.state}` as MessageKey)
        }
      />
      {i.flapping && <span className="text-meta text-muted-foreground">{t("oa.flapping")}</span>}
    </span>
  );
}

function IncidentSheet({
  scope,
  id,
  writable,
  onOpenChange,
}: {
  scope: AlertScope;
  id: string | null;
  writable: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Sheet open={id != null} onOpenChange={onOpenChange}>
      <SheetPopup
        size="lg"
        // focus the sheet itself: a focused close button shows its tooltip over the title
        initialFocus={() =>
          document.querySelector<HTMLElement>('[data-slot="sheet-popup"]') ?? true
        }
      >
        {id && <IncidentDetail scope={scope} id={id} writable={writable} />}
      </SheetPopup>
    </Sheet>
  );
}

function IncidentDetail({
  scope,
  id,
  writable,
}: {
  scope: AlertScope;
  id: string;
  writable: boolean;
}) {
  const q = useOpQuery<OpsIncident & { deliveries?: OpsDelivery[] }>("alert_incidents.get", {
    ...scope,
    id,
  });
  const ack = useOpMutation<OpsIncident>("alert_incidents.ack", {
    onSuccess: () => toast.success(t("oa.acked_toast")),
    onError: (e) => toast.error(e),
  });
  const resolve = useOpMutation<OpsIncident>("alert_incidents.resolve", {
    onSuccess: () => toast.success(t("oa.resolved_toast")),
    onError: (e) => toast.error(e),
  });
  const test = useOpMutation<unknown>("alert_incidents.notify_test", {
    onSuccess: () => toast.success(t("oa.notify_test_done")),
    onError: (e) => toast.error(e),
  });
  const i = q.data;
  // the value's unit comes from the rule's metric (the incident only carries the number)
  const rule = useOpQuery<OpsRule>(
    "alert_rules.get",
    { ...scope, id: i?.rule_id },
    { enabled: !!i?.rule_id },
  );
  const unit = useMetrics(scope.org_id).get(rule.data?.metric ?? "")?.unit;
  if (q.isError && !i) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!i) return null;
  const open = i.state !== "resolved";
  const facts: [string, ReactNode][] = [
    [t("oa.state"), <IncidentState key="s" i={i} />],
    [t("oa.severity"), severityLabel(i.severity)],
    [t("oa.value"), formatValue(i.value, unit)],
    [t("oa.source"), t(`oa.source_${i.source}` as MessageKey)],
    [t("oa.started"), <Ago key="a" iso={i.started_at} />],
  ];
  if (i.resolved_at) facts.push([t("oa.state_resolved"), <Ago key="r" iso={i.resolved_at} />]);
  return (
    <>
      <SheetHeader>
        <SheetTitle>{i.title}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {i.summary && <p className="text-sm">{i.summary}</p>}
        <dl className="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
          {facts.map(([k, v]) => (
            <div key={k} className="contents">
              <dt className="text-muted-foreground">{k}</dt>
              <dd className="min-w-0">{v}</dd>
            </div>
          ))}
        </dl>
        {Object.keys(i.labels ?? {}).length > 0 && (
          <section className="flex flex-col gap-2">
            <h3 className="font-medium text-sm">{t("oa.labels")}</h3>
            <div className="flex flex-wrap gap-1.5">
              {Object.entries(i.labels ?? {}).map(([k, v]) => (
                <span key={k} className="rounded-sm border px-1.5 py-0.5 font-mono text-meta">
                  {k}={String(v)}
                </span>
              ))}
            </div>
          </section>
        )}
        <section className="flex flex-col gap-2">
          <h3 className="font-medium text-sm">{t("oa.deliveries")}</h3>
          <Deliveries rows={i.deliveries ?? []} />
        </section>
      </SheetBody>
      {writable && (
        <SheetFooter>
          <Button
            variant="ghost"
            loading={test.isPending}
            onClick={() => test.mutate({ ...scope, id })}
          >
            {t("oa.notify_test")}
          </Button>
          {open && !i.acked_at && (
            <Button
              variant="outline"
              loading={ack.isPending}
              onClick={() => ack.mutate({ ...scope, id })}
            >
              {t("oa.ack")}
            </Button>
          )}
          {open && (
            <Button loading={resolve.isPending} onClick={() => resolve.mutate({ ...scope, id })}>
              {t("oa.resolve")}
            </Button>
          )}
        </SheetFooter>
      )}
    </>
  );
}

const DELIVERY_TONE: Record<string, "success" | "error" | "warning" | "neutral" | "info"> = {
  sent: "success",
  failed: "error",
  pending: "info",
  deferred: "warning",
  suppressed: "neutral",
  summarized: "neutral",
};

function Deliveries({ rows }: { rows: OpsDelivery[] }) {
  const columns: Column<OpsDelivery>[] = [
    {
      id: "channel",
      header: t("oa.d_channel"),
      title: (d) => d.error ?? undefined,
      cell: (d) => (
        <TwoLine
          primary={d.integration}
          secondary={
            d.error ? <span className="text-destructive-foreground">{d.error}</span> : undefined
          }
        />
      ),
    },
    {
      id: "transition",
      header: t("oa.d_transition"),
      cell: (d) => t(`oa.t_${d.transition}` as MessageKey),
    },
    {
      id: "status",
      header: t("oa.d_status"),
      cell: (d) => (
        <StatusBadge
          tone={DELIVERY_TONE[d.status ?? ""] ?? "neutral"}
          label={t(`oa.s_${d.status}` as MessageKey)}
        />
      ),
    },
    {
      id: "when",
      header: t("oa.d_when"),
      cell: (d) => <Ago iso={d.sent_at ?? d.inserted_at} />,
    },
  ];
  return (
    <DataGrid
      id="ops-alert-deliveries"
      label={t("oa.deliveries")}
      columns={columns}
      rows={rows}
      rowKey={(d) => d.id ?? ""}
      lines={2}
      controls={false}
      empty={<p className="py-4 text-muted-foreground text-sm">{t("oa.no_deliveries")}</p>}
    />
  );
}
