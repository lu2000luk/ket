// The table tabs of a node (26 §26, #557): processes, containers, GPUs, runtimes (attached ones measured, detected
// ones with "Add watch"), checks (up/down with "Create alert"), its logs (service krm, resource ket.krm.monitor),
// the Config tab (the schema-driven editor) and the Token tab (tokens, rotate/revoke, install commands).

import { useQueries } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { Ban, Eye, RefreshCw } from "lucide-react";
import { useState } from "react";
import { Confirm } from "@/components/data/parts";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { CommandTabs } from "@/components/nodes/add-node";
import { NodeConfigEditor } from "@/components/nodes/config-editor";
import { useMonitorStatus } from "@/components/nodes/node-page";
import {
  AlertButton,
  type MetricColumn,
  MetricTable,
  type TableRow,
} from "@/components/nodes/parts";
import { LogsGrid } from "@/components/otel/parts";
import { Section } from "@/components/page";
import { Ago, useScope } from "@/components/scripts/parts";
import { ConfirmButton, ShownOnce } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { alertHref, type MonitorStatus } from "@/lib/nodes";
import type { LogRecord } from "@/lib/otel";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type Rows = { rows?: TableRow[]; truncated?: boolean };
type Token = NonNullable<Out<"krm_monitors.tokens">["tokens"]>[number];
type Obj = Record<string, unknown>;

function useRows(op: string, envId: string, monitorId: string, enabled: boolean) {
  return useOpQuery<Rows>(
    op as "krm_metrics.processes",
    { env_id: envId, monitors: [monitorId], limit: 500 },
    { enabled, refetchInterval: 15_000 },
  );
}

/** A table tab: rows of one monitor from a krm_metrics table Op. */
function TableTab({
  op,
  id,
  monitorId,
  keys,
  metrics,
  empty,
  extra,
}: {
  op: string;
  id: string;
  monitorId: string;
  keys: { key: string; label: string; mono?: boolean; wide?: boolean }[];
  metrics: MetricColumn[];
  empty: string;
  extra?: Column<TableRow>[];
}) {
  const { project, env } = useScope();
  const readable = can(project, "analytics:read");
  const q = useRows(op, env.id, monitorId, readable);
  if (!readable) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  return (
    <MetricTable
      id={id}
      label={t(`nodes.tab_${id.replace("node-", "")}` as "nodes.tab_processes")}
      rows={q.data?.rows}
      loading={q.isPending}
      keys={keys}
      metrics={metrics}
      extra={extra}
      empty={<EmptyState variant="no-results" title={empty} />}
    />
  );
}

export function NodeProcesses({ monitorId }: { monitorId: string }) {
  return (
    <TableTab
      op="krm_metrics.processes"
      id="node-processes"
      monitorId={monitorId}
      keys={[
        { key: "process.name", label: t("nodes.process") },
        { key: "process.pid", label: "PID", mono: true },
        { key: "process.owner", label: t("nodes.user") },
      ]}
      metrics={[
        { metric: "process.cpu.utilization", label: t("nodes.cpu"), unit: "1" },
        { metric: "process.memory.usage", label: t("nodes.memory"), unit: "By" },
        { metric: "process.thread.count", label: t("nodes.threads"), unit: "{thread}", wide: true },
        {
          metric: "process.open_file_descriptor.count",
          label: t("nodes.fds"),
          unit: "{fd}",
          wide: true,
        },
        { metric: "process.uptime", label: t("nodes.uptime"), unit: "s" },
      ]}
      empty={t("nodes.no_processes")}
    />
  );
}

export function NodeContainers({ monitorId }: { monitorId: string }) {
  return (
    <TableTab
      op="krm_metrics.containers"
      id="node-containers"
      monitorId={monitorId}
      keys={[
        { key: "container.name", label: t("nodes.container") },
        { key: "container.image.name", label: t("nodes.image"), mono: true },
        { key: "container.runtime", label: t("nodes.runtime"), wide: true },
      ]}
      metrics={[
        { metric: "container.cpu.utilization", label: t("nodes.cpu"), unit: "1" },
        { metric: "container.memory.usage", label: t("nodes.memory"), unit: "By" },
        {
          metric: "container.memory.limit",
          label: t("nodes.memory_limit"),
          unit: "By",
          wide: true,
        },
        { metric: "container.restarts", label: t("nodes.restarts"), unit: "{restart}" },
      ]}
      empty={t("nodes.no_containers")}
    />
  );
}

const GPU_METRICS: MetricColumn[] = [
  { metric: "hw.gpu.utilization", label: t("nodes.utilization"), unit: "1" },
  { metric: "hw.gpu.memory.usage", label: t("nodes.memory"), unit: "By" },
  { metric: "hw.gpu.memory.limit", label: t("nodes.memory_limit"), unit: "By", wide: true },
  { metric: "hw.gpu.temperature", label: t("nodes.temperature"), unit: "Cel" },
  { metric: "hw.gpu.power", label: t("nodes.power"), unit: "W" },
];

/** GPUs: the newest point of each hw.gpu.* metric of this node, one row per GPU (`hw.id`). */
export function NodeGpus({ monitorId }: { monitorId: string }) {
  const { project, env } = useScope();
  const api = useApi();
  const readable = can(project, "analytics:read");
  const results = useQueries({
    queries: GPU_METRICS.map((m) => ({
      ...opQuery<{ points?: { labels?: Record<string, string>; value?: number }[] }>(
        api,
        "krm_metrics.latest",
        { env_id: env.id, metric: m.metric, monitors: [monitorId] },
      ),
      enabled: readable,
      refetchInterval: 15_000,
    })),
  });
  if (!readable) return <NoAccess />;
  const rows = new Map<string, TableRow>();
  results.forEach((r, i) => {
    for (const p of r.data?.points ?? []) {
      const labels = p.labels ?? {};
      const id = labels["hw.id"] ?? labels.gpu ?? "0";
      const row = rows.get(id) ?? {
        key: { "hw.id": id, "hw.name": labels["hw.name"] ?? null },
        metrics: {},
      };
      if (row.metrics) row.metrics[GPU_METRICS[i].metric] = p.value ?? null;
      rows.set(id, row);
    }
  });
  return (
    <MetricTable
      id="node-gpus"
      label={t("nodes.tab_gpus")}
      rows={results.some((r) => r.isPending) ? undefined : [...rows.values()]}
      loading={results.some((r) => r.isPending)}
      keys={[
        { key: "hw.id", label: "GPU", mono: true },
        { key: "hw.name", label: t("nodes.model") },
      ]}
      metrics={GPU_METRICS}
      empty={<EmptyState variant="no-results" title={t("nodes.no_gpus")} />}
    />
  );
}

function upColumn(metric: string): Column<TableRow> {
  return {
    id: "up",
    header: t("nodes.status"),
    className: "w-24",
    cell: (r) => {
      const up = r.metrics?.[metric];
      if (up == null) return <span className="text-muted-foreground">—</span>;
      return up >= 1 ? (
        <StatusBadge tone="success" label={t("nodes.up")} />
      ) : (
        <StatusBadge tone="error" label={t("nodes.down")} />
      );
    },
  };
}

type Detected = { monitor_id?: string; runtime?: Obj };

export function NodeRuntimes({ monitorId }: { monitorId: string }) {
  const { project, env } = useScope();
  const write = can(project, "monitors:write");
  const detected = useOpQuery<{ runtimes?: Detected[]; total?: number }>("krm_runtimes.detected", {
    env_id: env.id,
    monitor: monitorId,
  });
  const cfg = useOpQuery<{ config?: Obj }>("krm_config.get", {
    env_id: env.id,
    monitor: monitorId,
  });
  const watch = useOpMutation("krm_config.update", {
    onSuccess: () => toast.success(t("nodes.watch_added")),
    onError: (e) => toast.error(e),
  });
  const shown = detected.data?.runtimes?.length ?? 0;
  const targets = (cfg.data?.config?.runtimes as Obj[] | undefined) ?? [];
  const isWatched = (r: Obj) => {
    const exe = String(r.exe ?? "");
    return targets.some((w) => {
      if (w.runtime !== r.runtime) return false;
      if (w.pid != null) return w.pid === r["process.pid"];
      const want = (w.match as Obj | null | undefined)?.exe;
      return want == null || want === exe || want === exe.split(/[\\/]/).pop();
    });
  };
  const columns: Column<Detected>[] = [
    {
      id: "runtime",
      header: t("nodes.runtime"),
      cell: (d) => <Truncate>{String(d.runtime?.runtime ?? "—")}</Truncate>,
    },
    {
      id: "version",
      header: t("nodes.version"),
      className: "w-28",
      cell: (d) => <span className="tabular-nums">{String(d.runtime?.version ?? "—")}</span>,
    },
    {
      id: "pid",
      header: "PID",
      className: "w-24 max-lg:hidden",
      cell: (d) => (
        <span className="font-mono text-mono">{String(d.runtime?.["process.pid"] ?? "—")}</span>
      ),
    },
    {
      id: "exe",
      header: t("nodes.executable"),
      className: "max-w-80",
      title: (d) => String(d.runtime?.exe ?? ""),
      cell: (d) => (
        <Truncate title={String(d.runtime?.exe ?? "")}>
          <span className="font-mono text-mono">{String(d.runtime?.exe ?? "—")}</span>
        </Truncate>
      ),
    },
    {
      id: "watch",
      header: "",
      className: "w-32",
      cell: (d) => {
        const r = d.runtime ?? {};
        if (isWatched(r))
          return <span className="text-meta text-muted-foreground">{t("nodes.watching")}</span>;
        if (!write) return null;
        return (
          <Button
            size="xs"
            variant="outline"
            loading={watch.isPending}
            disabled={!cfg.data}
            onClick={(e) => {
              e.stopPropagation();
              const base = String(r.exe ?? r.runtime)
                .split(/[\\/]/)
                .pop()
                ?.slice(0, 60) as string;
              let name = base;
              for (let i = 2; targets.some((w) => w.name === name); i++) name = `${base}-${i}`;
              const target = { name, runtime: r.runtime, match: { exe: r.exe } };
              watch.mutate({
                env_id: env.id,
                monitor: monitorId,
                patch: { runtimes: [...targets, target] },
                summary: t("nodes.watch_summary", { runtime: String(r.runtime ?? "") }),
              });
            }}
          >
            <Eye aria-hidden />
            {t("nodes.add_watch")}
          </Button>
        );
      },
    },
  ];
  return (
    <div className="flex flex-col gap-8">
      <Section title={t("nodes.attached")}>
        <TableTab
          op="krm_metrics.runtimes"
          id="node-runtimes"
          monitorId={monitorId}
          keys={[
            { key: "target", label: t("nodes.target") },
            { key: "runtime", label: t("nodes.runtime") },
            { key: "process.pid", label: "PID", mono: true },
            { key: "service.name", label: t("nodes.service") },
          ]}
          metrics={[
            { metric: "krm.runtime.cpu.utilization", label: t("nodes.cpu"), unit: "1" },
            { metric: "krm.runtime.memory.usage", label: t("nodes.memory"), unit: "By" },
            { metric: "krm.runtime.memory.heap", label: t("nodes.heap"), unit: "By" },
            { metric: "krm.runtime.thread.count", label: t("nodes.threads"), unit: "{thread}" },
          ]}
          extra={[upColumn("krm.runtime.up")]}
          empty={t("nodes.no_attached")}
        />
      </Section>
      <Section title={t("nodes.detected")}>
        {detected.isError ? (
          <QueryError error={detected.error} retry={() => detected.refetch()} className="" />
        ) : (
          <DataGrid
            id="node-detected"
            label={t("nodes.detected")}
            columns={columns}
            rows={detected.data?.runtimes}
            loading={detected.isPending}
            rowKey={(d) => `${d.runtime?.runtime}/${d.runtime?.["process.pid"]}`}
            empty={<EmptyState variant="no-results" title={t("nodes.no_detected")} />}
          />
        )}
        {shown < (detected.data?.total ?? 0) && (
          <p className="text-meta text-muted-foreground tabular-nums">
            {t("nodes.detected_of", { shown, total: detected.data?.total ?? 0 })}
          </p>
        )}
      </Section>
    </div>
  );
}

export function NodeChecks({ monitorId }: { monitorId: string }) {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const name = useMonitorStatus(env.id, monitorId).data?.name ?? monitorId;
  const alerts = can(project, "alerts:write");
  return (
    <TableTab
      op="krm_metrics.checks"
      id="node-checks"
      monitorId={monitorId}
      keys={[
        { key: "check", label: t("nodes.check") },
        { key: "kind", label: t("nodes.kind") },
        { key: "target", label: t("nodes.target"), mono: true },
      ]}
      metrics={[
        { metric: "krm.check.duration", label: t("nodes.duration"), unit: "s" },
        { metric: "krm.check.status_code", label: t("nodes.status_code"), unit: "{code}" },
        { metric: "krm.check.tls.days_left", label: t("nodes.tls_days"), unit: "{day}" },
      ]}
      empty={t("nodes.no_checks")}
      extra={[
        upColumn("krm.check.up"),
        ...(alerts
          ? [
              {
                id: "alert",
                header: "",
                className: "w-12",
                cell: (r: TableRow) => {
                  const check = r.key?.check ?? "";
                  return (
                    <AlertButton
                      href={alertHref(base, {
                        kind: "krm.check",
                        monitor: name,
                        labels: check ? { check } : {},
                        name: `${name} ${check}`,
                      })}
                    />
                  );
                },
              },
            ]
          : []),
      ]}
    />
  );
}

export function NodeLogs({ monitorId }: { monitorId: string }) {
  const { org, project, env } = useScope();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const name = useMonitorStatus(env.id, monitorId).data?.name;
  const readable = can(project, "analytics:read");
  const pages = useOpPages<{ logs: LogRecord[]; next: string | null }>(
    "otel_logs.search",
    {
      env_id: env.id,
      service: "krm",
      resource: [{ key: "ket.krm.monitor", value: name ?? "" }],
      limit: 100,
    },
    { enabled: readable && !!name },
  );
  if (!readable) return <NoAccess />;
  if (pages.isError)
    return <QueryError error={pages.error} retry={() => pages.refetch()} className="" />;
  const href = `${base}/logs?${new URLSearchParams({ service: "krm", res: `ket.krm.monitor=${name ?? ""}` })}`;
  return (
    <LogsGrid
      id="node-logs"
      rows={pages.data?.pages.flatMap((p) => p.logs ?? [])}
      loading={pages.isPending}
      paging={pages}
      showTrace={false}
      toolbar={
        <div className="flex w-full justify-end">
          <Button size="sm" variant="outline" render={<Link to={href as "/"} />}>
            {t("nodes.open_in_logs")}
          </Button>
        </div>
      }
      empty={<EmptyState variant="no-results" title={t("nodes.no_logs")} />}
    />
  );
}

export function NodeConfig({ monitorId }: { monitorId: string }) {
  const { project, env } = useScope();
  const m = useMonitorStatus(env.id, monitorId).data as MonitorStatus | undefined;
  return (
    <NodeConfigEditor
      envId={env.id}
      monitor={monitorId}
      online={m?.state === "online" || m?.state === "degraded"}
      inventory={m?.inventory}
      readOnly={!can(project, "monitors:write")}
    />
  );
}

export function NodeToken({ monitorId }: { monitorId: string }) {
  const { project, env } = useScope();
  const admin = can(project, "monitors:admin");
  const tokens = useOpQuery<{ tokens: Token[] }>(
    "krm_monitors.tokens",
    { env_id: env.id, monitor: monitorId },
    { enabled: admin },
  );
  const cmds = useOpQuery<Out<"krm_monitors.install_commands">>(
    "krm_monitors.install_commands",
    { env_id: env.id, monitor: monitorId },
    { enabled: admin, staleTime: Number.POSITIVE_INFINITY },
  );
  const [minted, setMinted] = useState<string | null>(null);
  const [revoking, setRevoking] = useState<Token | null>(null);
  const rotate = useOpMutation<{ token?: string }>("krm_monitors.rotate_token", {
    onSuccess: (r) => setMinted(r.token ?? null),
    onError: (e) => toast.error(e),
  });
  const revoke = useOpMutation("krm_monitors.revoke_token", {
    onSuccess: () => {
      setRevoking(null);
      toast.success(t("nodes.token_revoked"));
    },
    onError: (e) => toast.error(e),
  });
  if (!admin) return <NoAccess />;
  const columns: Column<Token>[] = [
    { id: "name", header: t("nodes.name"), cell: (k) => <Truncate>{k.name || "—"}</Truncate> },
    {
      id: "prefix",
      header: t("nodes.token"),
      className: "w-48",
      cell: (k) => <span className="font-mono text-mono">{k.display_prefix}…</span>,
    },
    {
      id: "scopes",
      header: t("nodes.scopes"),
      className: "max-w-56 max-lg:hidden",
      cell: (k) => <Truncate>{(k.scopes ?? []).join(", ")}</Truncate>,
    },
    {
      id: "used",
      header: t("nodes.last_used"),
      className: "w-28",
      cell: (k) => <Ago at={k.last_used_at} />,
    },
    {
      id: "expires",
      header: t("nodes.expires"),
      className: "w-28",
      cell: (k) =>
        k.expires_at ? <Ago at={k.expires_at} /> : <span className="text-muted-foreground">—</span>,
    },
    {
      id: "created",
      header: t("nodes.created"),
      className: "w-28 max-lg:hidden",
      cell: (k) => <Ago at={k.created_at} />,
    },
  ];
  return (
    <div className="flex flex-col gap-8">
      <Section
        title={t("nodes.tokens")}
        actions={
          <ConfirmButton
            variant="outline"
            label={
              <>
                <RefreshCw aria-hidden />
                {t("nodes.rotate")}
              </>
            }
            title={t("nodes.rotate_title")}
            description={t("nodes.rotate_body")}
            confirmLabel={t("nodes.rotate")}
            pending={rotate.isPending}
            onConfirm={() => rotate.mutate({ env_id: env.id, monitor: monitorId })}
          />
        }
      >
        {minted && <ShownOnce label={t("nodes.token_rotated")} secret={minted} />}
        {tokens.isError ? (
          <QueryError error={tokens.error} retry={() => tokens.refetch()} className="" />
        ) : (
          <DataGrid
            id="node-tokens"
            label={t("nodes.tokens")}
            columns={columns}
            rows={tokens.data?.tokens}
            loading={tokens.isPending}
            rowKey={(k) => k.id ?? ""}
            rowActions={(k) => [
              {
                id: "revoke",
                label: t("nodes.revoke"),
                icon: <Ban aria-hidden />,
                destructive: true,
                confirm: "dialog",
                onSelect: () => setRevoking(k),
              },
            ]}
            empty={<EmptyState variant="no-results" title={t("nodes.no_tokens")} />}
          />
        )}
      </Section>
      <Section title={t("nodes.install")}>
        {cmds.isError ? (
          <QueryError error={cmds.error} retry={() => cmds.refetch()} className="" />
        ) : (
          <CommandTabs commands={cmds.data?.commands} />
        )}
      </Section>
      <Confirm
        open={revoking != null}
        onOpenChange={(o) => !o && setRevoking(null)}
        title={t("nodes.revoke_title", { name: revoking?.name || revoking?.display_prefix || "" })}
        description={t("nodes.revoke_body")}
        action={t("nodes.revoke")}
        loading={revoke.isPending}
        onConfirm={() =>
          revoking && revoke.mutate({ env_id: env.id, monitor: monitorId, key_id: revoking.id })
        }
      />
    </div>
  );
}
