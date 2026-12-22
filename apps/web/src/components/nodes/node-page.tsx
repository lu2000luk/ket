// A node's page (26 §26, #557): the header (state, OS, version, last seen; edit, enable/disable, delete) over link
// tabs, and the Overview tab: live charts of the node from `live_metrics.stream` (CPU by state, per core, load,
// memory, swap, filesystems, temperatures; network as a rate from krm_metrics.query), each with "Create alert",
// beside its facts and collectors. The Ket tab (self-monitors only) charts Ket's own internals the same way.
import { Outlet, useNavigate } from "@tanstack/react-router";
import { ArrowUpCircle, Pause, Pencil, Play, Trash2 } from "lucide-react";
import { type FormEvent, useMemo, useState } from "react";
import { ConfirmDelete } from "@/components/ai/parts";
import { parseLabels, useProfileOptions } from "@/components/nodes/add-node";
import { Labels } from "@/components/nodes/nodes-list";
import { LiveChart, NodeState } from "@/components/nodes/parts";
import {
  DetailLayout,
  FactsList,
  Page,
  PageHeader,
  type PageTab,
  SidePanel,
} from "@/components/page";
import { Ago, useScope } from "@/components/scripts/parts";
import { NoAccess, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldError, FieldLabel } from "@/components/ui/field";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { fmtBytes } from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { type LiveSeries, useLiveMetrics } from "@/lib/live";
import { alertHref, type ChartSpec, type MonitorStatus, monitorSubs, osText } from "@/lib/nodes";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Obj = Record<string, unknown>;

export function useMonitorStatus(envId: string, monitor: string) {
  return useOpQuery<MonitorStatus>(
    "krm_monitors.status",
    { env_id: envId, monitor },
    { refetchInterval: 15_000 },
  );
}

const asArray = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);

/** Whether the node's inventory lists GPUs (the GPUs tab shows only then). */
export const hasGpus = (m: MonitorStatus | undefined) =>
  asArray((m?.inventory as Obj | undefined)?.gpus).length > 0;

const TABS: [string, MessageKey][] = [
  ["", "nodes.tab_overview"],
  ["/processes", "nodes.tab_processes"],
  ["/containers", "nodes.tab_containers"],
  ["/gpus", "nodes.tab_gpus"],
  ["/runtimes", "nodes.tab_runtimes"],
  ["/checks", "nodes.tab_checks"],
  ["/logs", "nodes.tab_logs"],
  ["/ket", "nodes.tab_ket"],
  ["/config", "nodes.tab_config"],
  ["/token", "nodes.tab_token"],
];

export function NodeLayout({ monitorId }: { monitorId: string }) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const q = useMonitorStatus(env.id, monitorId);
  const [editing, setEditing] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const write = can(project, "monitors:write");
  const enable = useOpMutation("krm_monitors.enable", { onError: (e) => toast.error(e) });
  const disable = useOpMutation("krm_monitors.disable", { onError: (e) => toast.error(e) });
  const del = useOpMutation("krm_monitors.delete", {
    onSuccess: () => {
      toast.success(t("nodes.deleted"));
      void navigate({ href: `${base}/nodes` });
    },
  });
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const here = `${base}/nodes/${monitorId}`;
  if (!can(project, "monitors:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const m = q.data;
  const tabs: PageTab[] = TABS.filter(
    ([sub]) =>
      (sub !== "/gpus" || hasGpus(m)) &&
      (sub !== "/ket" || !!m?.self) &&
      (sub !== "/token" || can(project, "monitors:admin")),
  ).map(([sub, label]) => ({ label: t(label), href: `${here}${sub}`, exact: sub === "" }));
  const disabled = m?.enabled === false;

  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        breadcrumb={[
          { label: t("nodes.title"), href: `${base}/nodes` },
          { label: m?.name ?? monitorId },
        ]}
        title={
          m ? (
            <span className="block truncate" title={m.name ?? undefined}>
              {m.name}
            </span>
          ) : (
            <Skeleton className="h-7 w-64" />
          )
        }
        description={
          m?.description ? (
            <span className="whitespace-pre-line break-words">{m.description}</span>
          ) : undefined
        }
        meta={
          m && (
            <>
              <NodeState state={m.state} reason={m.state_reason} />
              {m.hostname && m.hostname !== m.name && (
                <code className="text-mono">{m.hostname}</code>
              )}
              {osText(m) && <span>{osText(m)}</span>}
              {m.agent_version && (
                <span className="flex items-center gap-1 tabular-nums">
                  KRM {m.agent_version}
                  {m.update_available && (
                    <ArrowUpCircle
                      aria-label={t("nodes.update_available")}
                      className="size-3.5 text-warning-foreground"
                    />
                  )}
                </span>
              )}
              <span>
                {t("nodes.seen")} <Ago at={m.last_seen_at} />
              </span>
            </>
          )
        }
        actions={
          write &&
          m && (
            <Button variant="outline" onClick={() => setEditing(true)}>
              <Pencil aria-hidden />
              {t("nodes.edit")}
            </Button>
          )
        }
        overflow={
          write && m
            ? [
                {
                  id: "toggle",
                  label: disabled ? t("nodes.enable") : t("nodes.disable"),
                  icon: disabled ? <Play aria-hidden /> : <Pause aria-hidden />,
                  confirm: disabled
                    ? undefined
                    : {
                        title: t("nodes.disable_title", { name: m.name ?? "" }),
                        description: t("nodes.disable_body"),
                      },
                  onSelect: () =>
                    (disabled ? enable : disable).mutate({ env_id: env.id, monitor: monitorId }),
                },
                {
                  id: "delete",
                  label: t("nodes.delete"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDeleting(true),
                },
              ]
            : undefined
        }
        tabs={tabs}
      />
      {m ? <Outlet /> : <Skeleton className="h-64 w-full" />}
      {m && <EditSheet open={editing} onOpenChange={setEditing} monitor={m} />}
      {m && (
        <ConfirmDelete
          open={deleting}
          onOpenChange={setDeleting}
          title={t("nodes.delete_title", { name: m.name ?? "" })}
          description={t("nodes.delete_body")}
          confirmLabel={t("nodes.delete")}
          typed={m.name ?? ""}
          pending={del.isPending}
          error={del.error}
          onConfirm={() => del.mutate({ env_id: env.id, monitor: monitorId })}
        />
      )}
    </Page>
  );
}

function EditSheet({
  open,
  onOpenChange,
  monitor,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  monitor: MonitorStatus;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup size="sm">
        {open && <EditForm monitor={monitor} onDone={() => onOpenChange(false)} />}
      </SheetPopup>
    </Sheet>
  );
}

function EditForm({ monitor, onDone }: { monitor: MonitorStatus; onDone: () => void }) {
  const { env } = useScope();
  const options = useProfileOptions(env.id);
  const [description, setDescription] = useState(monitor.description ?? "");
  const [profiles, setProfiles] = useState<string[]>(monitor.profile_ids ?? []);
  const [labels, setLabels] = useState(
    Object.entries(monitor.labels ?? {})
      .map(([k, v]) => `${k}=${v}`)
      .join("\n"),
  );
  const parsed = parseLabels(labels);
  const save = useOpMutation("krm_monitors.update", {
    onSuccess: () => {
      toast.success(t("nodes.saved"));
      onDone();
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (!parsed) return;
    save.mutate({
      env_id: env.id,
      monitor: monitor.id ?? "",
      description: description.trim() || null,
      profile_ids: profiles,
      labels: parsed,
    });
  }
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{t("nodes.edit_title", { name: monitor.name ?? "" })}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("nodes.description")}</FieldLabel>
          <Textarea
            rows={3}
            value={description}
            maxLength={2000}
            onChange={(e) => setDescription(e.target.value)}
          />
        </Field>
        <Field>
          <FieldLabel>{t("nodes.profiles")}</FieldLabel>
          <Picker
            multiple
            label={t("nodes.profiles")}
            options={options}
            value={profiles}
            onChange={setProfiles}
            placeholder={t("nodes.no_profiles")}
          />
        </Field>
        <Field invalid={!parsed}>
          <FieldLabel>{t("nodes.labels")}</FieldLabel>
          <Textarea
            rows={4}
            value={labels}
            onChange={(e) => setLabels(e.target.value)}
            placeholder={"role=web\ndc=fra1"}
            className="font-mono"
          />
          {!parsed && <FieldError match>{t("nodes.labels_invalid")}</FieldError>}
        </Field>
      </SheetBody>
      <SheetFooter>
        <Button variant="outline" onClick={onDone}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={save.isPending}>
          {t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

// ---- overview ---------------------------------------------------------------------------------------------------------

const OVERVIEW: ChartSpec[] = [
  {
    id: "cpu",
    title: "CPU",
    metric: "system.cpu.utilization",
    agg: "avg",
    by: ["state"],
    matchers: [["state", "!=", "idle"]],
    unit: "ratio",
    mode: "stacked",
    label: "state",
  },
  {
    id: "cores",
    title: "CPU cores",
    metric: "krm.cpu.core.utilization",
    agg: "sum",
    by: ["cpu"],
    matchers: [["state", "!=", "idle"]],
    unit: "ratio",
    label: "cpu",
  },
  { id: "load1", title: "1m", metric: "system.cpu.load_average.1m", agg: "avg", unit: "number" },
  { id: "load5", title: "5m", metric: "system.cpu.load_average.5m", agg: "avg", unit: "number" },
  { id: "load15", title: "15m", metric: "system.cpu.load_average.15m", agg: "avg", unit: "number" },
  {
    id: "memory",
    title: "Memory",
    metric: "system.memory.usage",
    agg: "avg",
    by: ["state"],
    unit: "bytes",
    mode: "stacked",
    label: "state",
  },
  { id: "swap", title: "Swap", metric: "system.paging.utilization", agg: "avg", unit: "ratio" },
  {
    id: "fs",
    title: "Filesystems",
    metric: "system.filesystem.utilization",
    agg: "max",
    by: ["mountpoint"],
    unit: "ratio",
    label: "mountpoint",
  },
  {
    id: "temp",
    title: "Temperatures",
    metric: "hw.temperature",
    agg: "max",
    by: ["sensor"],
    unit: "celsius",
    label: "sensor",
  },
];

/** The chart titles are metric words; translated where the house has a key. */
const TITLE_KEYS: Record<string, MessageKey> = {
  cpu: "nodes.cpu",
  cores: "nodes.cpu_cores",
  load: "nodes.load",
  memory: "nodes.memory",
  swap: "nodes.swap",
  fs: "nodes.filesystems",
  temp: "nodes.temperatures",
  net: "nodes.network",
};
const titled = (c: ChartSpec): ChartSpec => ({
  ...c,
  title: TITLE_KEYS[c.id] ? t(TITLE_KEYS[c.id]) : c.title,
});

const WINDOW_S = 900;
const STEP_S = 15;

/** The network rate (bytes/s per interface and direction) from krm_metrics.query: the stream folds no rates. */
function useNetwork(envId: string, monitorId: string, enabled: boolean): LiveSeries[] | undefined {
  const [from] = useState(() => new Date(Date.now() - WINDOW_S * 1000).toISOString());
  const q = useOpQuery<{
    series?: { labels?: Record<string, string>; points?: [number, number | null][] }[];
  }>(
    "krm_metrics.query",
    {
      env_id: envId,
      metric: "system.network.io",
      monitors: [monitorId],
      aggregation: "rate",
      group_by: ["interface", "direction"],
      from,
      step_s: STEP_S,
    },
    { enabled, refetchInterval: STEP_S * 1000 },
  );
  if (!q.data) return q.isError ? [] : undefined;
  return (q.data.series ?? []).map((s) => ({ labels: s.labels ?? {}, points: s.points ?? [] }));
}

export function NodeOverview({ monitorId }: { monitorId: string }) {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const m = useMonitorStatus(env.id, monitorId).data;
  const readable = can(project, "analytics:read");
  const subs = useMemo(() => monitorSubs(OVERVIEW, monitorId), [monitorId]);
  const live = useLiveMetrics(env.id, subs, STEP_S, WINDOW_S, readable);
  const net = useNetwork(env.id, monitorId, readable);
  const ready = live.state !== "connecting" || Object.keys(live.series).length > 0;
  const seriesOf = (id: string) => live.series[id] ?? (ready ? [] : undefined);
  const load = (["load1", "load5", "load15"] as const).flatMap((id, i) =>
    (live.series[id] ?? []).map((s) => ({ ...s, labels: { window: ["1m", "5m", "15m"][i] } })),
  );
  const alert = (c: ChartSpec) =>
    can(project, "alerts:write")
      ? alertHref(base, {
          metric: c.metric,
          monitor: m?.name ?? monitorId,
          name: `${m?.name ?? monitorId} ${c.title}`,
        })
      : undefined;
  const charts: [ChartSpec, LiveSeries[] | undefined][] = [
    [titled(OVERVIEW[0]), seriesOf("cpu")],
    [titled(OVERVIEW[1]), seriesOf("cores")],
    [
      titled({
        id: "load",
        title: "Load",
        metric: "system.cpu.load_average.1m",
        agg: "avg",
        unit: "number",
        label: "window",
      }),
      load.length || ready ? load : undefined,
    ],
    [titled(OVERVIEW[5]), seriesOf("memory")],
    [titled(OVERVIEW[6]), seriesOf("swap")],
    [titled(OVERVIEW[7]), seriesOf("fs")],
    [
      titled({
        id: "net",
        title: "Network",
        metric: "system.network.io",
        agg: "rate",
        unit: "bytes_s",
      }),
      net,
    ],
    [titled(OVERVIEW[8]), seriesOf("temp")],
  ];
  return (
    <DetailLayout aside={m && <NodeFacts m={m} />}>
      {!readable ? (
        <NoAccess />
      ) : (
        <div className="grid grid-cols-[repeat(auto-fill,minmax(min(100%,18rem),1fr))] gap-4">
          {charts
            // temperatures only where the node has sensors
            .filter(([c, s]) => c.id !== "temp" || s === undefined || s.length > 0)
            .map(([c, s]) => (
              <LiveChart key={c.id} spec={c} series={s} alert={alert(c)} />
            ))}
        </div>
      )}
    </DetailLayout>
  );
}

const COLLECTOR_TONE: Record<string, Tone> = {
  ok: "success",
  slow: "warning",
  unavailable: "neutral",
  permission_denied: "warning",
  error: "error",
};

function NodeFacts({ m }: { m: MonitorStatus }) {
  const { env } = useScope();
  const profiles = useProfileOptions(env.id);
  const names = new Map(profiles.map((p) => [p.value, p.label]));
  const buffer = (m.buffer ?? {}) as Obj;
  const inventory = (m.inventory ?? {}) as Obj;
  const collectors = Object.entries((m.collectors ?? {}) as Record<string, Obj>).sort(([a], [b]) =>
    a.localeCompare(b),
  );
  return (
    <>
      <SidePanel title={t("nodes.details")}>
        <FactsList
          facts={[
            { label: t("nodes.id"), value: m.id ?? "", mono: true },
            { label: t("nodes.hostname"), value: m.hostname ?? "—" },
            { label: t("nodes.os"), value: osText(m) || "—" },
            ...(typeof inventory.cpus === "number"
              ? [{ label: t("nodes.cpus"), value: String(inventory.cpus) }]
              : []),
            { label: t("nodes.agent"), value: m.agent_version ?? "—" },
            {
              label: t("nodes.profiles"),
              value: (m.profile_ids ?? []).map((id) => names.get(id) ?? id).join(", ") || "—",
            },
            { label: t("nodes.labels"), value: <Labels labels={m.labels ?? {}} /> },
            {
              label: t("nodes.config"),
              value: m.config_version
                ? t("nodes.config_version_of", {
                    applied: m.applied_version ?? 0,
                    latest: m.config_version,
                  })
                : "—",
            },
            {
              label: t("nodes.buffer"),
              value:
                typeof buffer.bytes === "number"
                  ? `${fmtBytes(buffer.bytes)}${buffer.dropping ? ` · ${t("nodes.dropping")}` : ""}`
                  : "—",
            },
            ...(m.clock_skew_ms && Math.abs(m.clock_skew_ms) > 1000
              ? [{ label: t("nodes.clock_skew"), value: `${Math.round(m.clock_skew_ms / 1000)} s` }]
              : []),
            { label: t("nodes.state_since"), value: <Ago at={m.state_changed_at} /> },
            { label: t("nodes.created"), value: <Ago at={m.created_at} /> },
          ]}
        />
      </SidePanel>
      {collectors.length > 0 && (
        <SidePanel title={t("nodes.collectors")}>
          <ul className="flex flex-col">
            {collectors.map(([name, c]) => {
              const state = String(c.state ?? "ok");
              return (
                <li
                  key={name}
                  className="flex min-h-7 items-center justify-between gap-2 text-body"
                >
                  <span className="truncate">{name}</span>
                  <StatusBadge
                    tone={COLLECTOR_TONE[state] ?? "neutral"}
                    label={t(`nodes.collector_${state}` as MessageKey)}
                    title={[c.reason, c.error, c.grant].filter(Boolean).join(" · ") || undefined}
                  />
                </li>
              );
            })}
          </ul>
        </SidePanel>
      )}
    </>
  );
}

// ---- Ket (self-monitors) ----------------------------------------------------------------------------------------------

const KET: ChartSpec[] = [
  {
    id: "sched",
    title: "Schedulers",
    metric: "beam.scheduler.utilization.total",
    agg: "avg",
    unit: "ratio",
  },
  {
    id: "runq",
    title: "Run queue",
    metric: "beam.run_queue",
    agg: "max",
    by: ["type"],
    unit: "number",
    label: "type",
  },
  {
    id: "beam_mem",
    title: "BEAM memory",
    metric: "beam.memory",
    agg: "avg",
    by: ["type"],
    unit: "bytes",
    mode: "stacked",
    label: "type",
  },
  { id: "procs", title: "Processes", metric: "beam.processes", agg: "avg", unit: "number" },
  {
    id: "mq",
    title: "Largest message queue",
    metric: "beam.message_queue.max",
    agg: "max",
    by: ["process"],
    unit: "number",
    label: "process",
  },
  {
    id: "db",
    title: "App DB connections",
    metric: "ket.app_db.connections",
    agg: "avg",
    unit: "number",
  },
  {
    id: "oban",
    title: "Oldest job by queue",
    metric: "ket.oban.queue.oldest_age",
    agg: "max",
    by: ["queue"],
    unit: "seconds",
    label: "queue",
  },
];

export function NodeKet({ monitorId }: { monitorId: string }) {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const name = useMonitorStatus(env.id, monitorId).data?.name ?? monitorId;
  const readable = can(project, "analytics:read");
  const subs = useMemo(() => monitorSubs(KET, monitorId), [monitorId]);
  const live = useLiveMetrics(env.id, subs, STEP_S, WINDOW_S, readable);
  const ready = live.state !== "connecting" || Object.keys(live.series).length > 0;
  if (!readable) return <NoAccess />;
  return (
    <div className="grid grid-cols-[repeat(auto-fill,minmax(min(100%,18rem),1fr))] gap-4">
      {KET.map((raw) => {
        const c = { ...raw, title: t(`nodes.ket_${raw.id}` as MessageKey) };
        return (
          <LiveChart
            key={c.id}
            spec={c}
            series={live.series[c.id] ?? (ready ? [] : undefined)}
            alert={
              can(project, "alerts:write")
                ? alertHref(base, { metric: c.metric, monitor: name, name: `${name} ${c.title}` })
                : undefined
            }
          />
        );
      })}
    </div>
  );
}
