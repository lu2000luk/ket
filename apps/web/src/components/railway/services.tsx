// Instance settings → Railway, Services (27 §6.1, §7, §16 ideas 1–3, #575): every service the token sees with its
// tracking switch (Ket's own always on), Ket env, state and replicas; per service settings (sample rate, HTTP and
// volume metrics, log import, writes, measurements) and backfill; the polling streams with the API budget's
// stretch and each service's watermark and backfill progress; recent deployments.
import { History, Settings2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid, Truncate, TwoLine } from "@/components/data-grid";
import { Ago, Loaded, Section, SettingsForm, useSave } from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Progress, ProgressIndicator, ProgressTrack } from "@/components/ui/progress";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Service, Status } from "@/lib/railway";
import type { Out } from "@/lib/scripts";
import type { MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";
import { envChoices } from "./connect";
import { RailwayStatusBadge, Region, ShortId } from "./parts";

type Streams = Out<"railway_metrics.streams">;
type Stream = NonNullable<Streams["streams"]>[number];
type StreamService = NonNullable<Streams["services"]>[number];
type Deployment = NonNullable<Out<"railway_deployments.list">["deployments"]>[number];

const MEASUREMENTS = [
  "CPU_USAGE",
  "CPU_LIMIT",
  "MEMORY_USAGE_GB",
  "MEMORY_LIMIT_GB",
  "NETWORK_RX_GB",
  "NETWORK_TX_GB",
  "EPHEMERAL_DISK_USAGE_GB",
  "DISK_USAGE_GB",
  "BACKUP_USAGE_GB",
];

const seconds = (n: number | null | undefined) =>
  n == null ? "—" : t("rw.seconds", { n: formatNumber(n) });

export function RailwayServices({ org, status: s }: { org: MeOrg; status: Status }) {
  const install = s.connection?.id ?? "";
  return (
    <>
      <Services org={org} install={install} />
      <Streams orgId={org.id} install={install} />
      <Deployments orgId={org.id} install={install} />
    </>
  );
}

function Services({ org, install }: { org: MeOrg; install: string }) {
  const envs = envChoices(org);
  const envName = new Map(envs.map((e) => [e.value, e.label]));
  const q = useOpQuery<Out<"railway_services.list">>("railway_services.list", {
    org_id: org.id,
    id: install,
    limit: 100,
  });
  const [editing, setEditing] = useState<Service | null>(null);
  const [stopping, setStopping] = useState<Service | null>(null);
  const [backfill, setBackfill] = useState<Service | "all" | null>(null);
  const opts = (msg: string) => ({
    onSuccess: () => toast.success(msg),
    onError: (e: Error) => toast.error(e),
  });
  const track = useOpMutation("railway_services.track");
  const untrack = useOpMutation("railway_services.untrack");
  const toggle = (sv: Service, on: boolean) => {
    const name = sv.name ?? sv.service_id ?? "";
    const input = { org_id: org.id, id: install, service_id: sv.service_id };
    if (on) track.mutate(input, opts(t("rw.tracked_toast", { name })));
    else untrack.mutate(input, opts(t("rw.untracked_toast", { name })));
  };
  const columns: Column<Service>[] = [
    {
      id: "name",
      header: t("rw.name"),
      title: (sv) => sv.service_id,
      cell: (sv) => (
        <TwoLine
          primary={
            <span className="flex min-w-0 items-center gap-2">
              <span className="truncate">{sv.name ?? sv.service_id}</span>
              {sv.own && <Badge variant="secondary">{t("rw.own")}</Badge>}
            </span>
          }
          secondary={sv.monitor && sv.monitor !== sv.name ? sv.monitor : undefined}
        />
      ),
    },
    {
      id: "tracked",
      header: t("rw.tracked_col"),
      className: "w-20",
      cell: (sv) => (
        <Switch
          aria-label={t("rw.track", { name: sv.name ?? sv.service_id ?? "" })}
          checked={!!sv.tracked}
          disabled={!!sv.own || track.isPending || untrack.isPending}
          // off retires the service's nodes, so it asks first
          onCheckedChange={(v) => (v ? toggle(sv, v) : setStopping(sv))}
        />
      ),
    },
    {
      id: "env",
      header: t("rw.env"),
      className: "max-w-48",
      cell: (sv) => (
        <Truncate>{sv.tracked && sv.env_id ? (envName.get(sv.env_id) ?? sv.env_id) : "—"}</Truncate>
      ),
    },
    {
      id: "status",
      header: t("rw.deploy_status"),
      className: "w-32",
      cell: (sv) => <RailwayStatusBadge status={sv.deployment_status} />,
    },
    {
      id: "region",
      header: t("rw.region"),
      className: "hidden lg:table-cell",
      cell: (sv) => <Region id={sv.region} />,
    },
    {
      id: "replicas",
      header: t("rw.replicas"),
      numeric: true,
      className: "w-24",
      cell: (sv) =>
        sv.replicas == null ? (
          "—"
        ) : sv.per_replica === false ? (
          <span title={t("rw.per_deployment")}>{formatNumber(sv.replicas)}*</span>
        ) : (
          formatNumber(sv.replicas)
        ),
    },
    {
      id: "sample",
      header: t("rw.sample_s"),
      numeric: true,
      defaultHidden: true,
      cell: (sv) => (sv.tracked ? formatNumber(sv.sample_s ?? 30) : "—"),
    },
  ];
  const rows = [...(q.data?.services ?? [])].sort(
    (a, b) =>
      Number(!!b.own) - Number(!!a.own) ||
      Number(!!b.tracked) - Number(!!a.tracked) ||
      (a.name ?? "").localeCompare(b.name ?? ""),
  );
  return (
    <Section
      title={t("rw.services")}
      variant="bare"
      actions={
        <Button size="sm" variant="outline" onClick={() => setBackfill("all")}>
          {t("rw.backfill_all")}
        </Button>
      }
    >
      <ConfirmDialog
        open={!!stopping}
        onOpenChange={(o) => !o && setStopping(null)}
        title={t("rw.untrack_title", { name: stopping?.name ?? stopping?.service_id ?? "" })}
        description={t("rw.untrack_body")}
        confirmLabel={t("rw.untrack")}
        onConfirm={() => stopping && toggle(stopping, false)}
      />
      <div className="flex flex-col gap-3">
        {q.data?.reachable === false && (
          <Alert variant="warning">
            <AlertDescription>{t("rw.unreachable")}</AlertDescription>
          </Alert>
        )}
        <DataGrid
          id="railway-services"
          label={t("rw.services")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          loading={q.isPending}
          rowKey={(sv) => sv.service_id ?? ""}
          rowActions={(sv) =>
            sv.tracked
              ? [
                  {
                    id: "settings",
                    label: t("rw.settings"),
                    icon: <Settings2 aria-hidden />,
                    onSelect: () => setEditing(sv),
                  },
                  {
                    id: "backfill",
                    label: t("rw.backfill"),
                    icon: <History aria-hidden />,
                    onSelect: () => setBackfill(sv),
                  },
                ]
              : []
          }
          rowActionsLabel={(sv) =>
            t("rw.service_settings", { name: sv.name ?? sv.service_id ?? "" })
          }
          rowId={(sv) => sv.service_id}
          lines={2}
          empty={t("rw.services_empty")}
        />
      </div>
      <Dialog open={!!editing} onOpenChange={(o) => !o && setEditing(null)}>
        <DialogPopup>
          {editing && (
            <ServiceSettings
              orgId={org.id}
              install={install}
              service={editing}
              envs={envs}
              onDone={() => setEditing(null)}
            />
          )}
        </DialogPopup>
      </Dialog>
      <Dialog open={!!backfill} onOpenChange={(o) => !o && setBackfill(null)}>
        <DialogPopup size="sm">
          {backfill && (
            <Backfill
              orgId={org.id}
              install={install}
              service={backfill === "all" ? null : backfill}
              onDone={() => setBackfill(null)}
            />
          )}
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function ServiceSettings({
  orgId,
  install,
  service: sv,
  envs,
  onDone,
}: {
  orgId: string;
  install: string;
  service: Service;
  envs: { value: string; label: string }[];
  onDone: () => void;
}) {
  const save = useSave("railway_services.update", onDone);
  return (
    <>
      <DialogHeader>
        <DialogTitle>
          {t("rw.service_settings", { name: sv.name ?? sv.service_id ?? "" })}
        </DialogTitle>
      </DialogHeader>
      <SettingsForm
        dialog
        fields={[
          { name: "env_id", label: t("rw.env"), kind: "select", options: envs },
          { name: "sample_s", label: t("rw.sample_s"), kind: "number", min: 10, max: 300, step: 1 },
          { name: "http_metrics", label: t("rw.http_metrics"), kind: "bool" },
          { name: "volumes", label: t("rw.volumes"), kind: "bool" },
          { name: "logs", label: t("rw.logs"), kind: "bool" },
          { name: "build_logs", label: t("rw.build_logs"), kind: "bool" },
          ...(sv.own
            ? []
            : [{ name: "allow_writes", label: t("rw.allow_writes"), kind: "bool" as const }]),
          {
            name: "measurements",
            label: t("rw.measurements"),
            kind: "multi",
            options: MEASUREMENTS.map((m) => ({ value: m, label: m })),
            optional: true,
          },
        ]}
        value={{
          env_id: sv.env_id ?? "",
          sample_s: sv.sample_s ?? 30,
          http_metrics: sv.http_metrics !== false,
          volumes: sv.volumes !== false,
          logs: !!sv.logs,
          build_logs: !!sv.build_logs,
          allow_writes: !!sv.allow_writes,
          measurements: sv.measurements ?? [],
        }}
        pending={save.isPending}
        onSave={(v) => save.mutate({ org_id: orgId, id: install, service_id: sv.service_id, ...v })}
      />
    </>
  );
}

function Backfill({
  orgId,
  install,
  service,
  onDone,
}: {
  orgId: string;
  install: string;
  service: Service | null;
  onDone: () => void;
}) {
  const save = useSave("railway_metrics.backfill", onDone, t("rw.backfill_started"));
  return (
    <>
      <DialogHeader>
        <DialogTitle>
          {service
            ? `${t("rw.backfill_title")} · ${service.name ?? service.service_id}`
            : t("rw.backfill_title")}
        </DialogTitle>
      </DialogHeader>
      <SettingsForm
        dialog
        saveLabel={t("rw.backfill")}
        fields={[
          {
            name: "days",
            label: t("rw.days"),
            kind: "number",
            min: 1,
            max: 30,
            step: 1,
            required: true,
            help: t("rw.days_hint"),
          },
        ]}
        value={{}}
        extra={{ days: 7 }}
        pending={save.isPending}
        onSave={(v) =>
          save.mutate({
            org_id: orgId,
            id: install,
            ...(service ? { service_id: service.service_id } : {}),
            ...v,
          })
        }
      />
    </>
  );
}

function Streams({ orgId, install }: { orgId: string; install: string }) {
  const q = useOpQuery<Streams>(
    "railway_metrics.streams",
    { org_id: orgId, id: install },
    { refetchInterval: 30_000 },
  );
  const columns: Column<Stream>[] = [
    {
      id: "name",
      header: t("rw.stream"),
      cell: (x) => t(`rw.stream.${x.name}` as MessageKey),
    },
    {
      id: "prio",
      header: t("rw.priority"),
      numeric: true,
      className: "w-20",
      cell: (x) => x.priority ?? "—",
    },
    { id: "every", header: t("rw.every"), numeric: true, cell: (x) => seconds(x.every_s) },
    {
      id: "stretch",
      header: t("rw.stretch"),
      numeric: true,
      cell: (x) =>
        (x.stretch ?? 1) > 1 ? <span className="text-warning-foreground">×{x.stretch}</span> : "×1",
    },
    { id: "eff", header: t("rw.effective"), numeric: true, cell: (x) => seconds(x.effective_s) },
    {
      id: "calls",
      header: t("rw.calls"),
      numeric: true,
      defaultHidden: true,
      cell: (x) => x.calls ?? "—",
    },
    { id: "last", header: t("rw.last_run"), cell: (x) => <Ago at={x.last_run_at} /> },
    {
      id: "error",
      header: t("rw.error"),
      className: "hidden lg:table-cell",
      title: (x) => x.error ?? undefined,
      cell: (x) =>
        x.error ? (
          <StatusBadge tone="error" label={x.error} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];
  const svcColumns: Column<StreamService>[] = [
    { id: "name", header: t("rw.service"), cell: (x) => x.name ?? <ShortId id={x.service_id} /> },
    { id: "wm", header: t("rw.watermark"), cell: (x) => <Ago at={x.watermark} /> },
    {
      id: "bf",
      header: t("rw.backfill_progress"),
      className: "min-w-48",
      cell: (x) =>
        x.backfill ? (
          <Progress
            value={Math.round((x.backfill.progress ?? 0) * 100)}
            aria-label={`${t("rw.backfill_progress")} ${x.name ?? ""}`}
            className="flex-row items-center gap-2"
          >
            <ProgressTrack className="flex-1">
              <ProgressIndicator />
            </ProgressTrack>
            <span className="w-10 text-right text-meta tabular-nums">
              {Math.round((x.backfill.progress ?? 0) * 100)}%
            </span>
          </Progress>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];
  return (
    <Section
      title={t("rw.streams")}
      variant="bare"
      actions={
        q.data?.throttled ? <StatusBadge tone="warning" label={t("rw.throttled")} /> : undefined
      }
    >
      <Loaded q={q}>
        {(v) => (
          <div className="flex flex-col gap-4">
            <DataGrid
              id="railway-streams"
              label={t("rw.streams")}
              columns={columns}
              rows={v.streams ?? []}
              rowKey={(x) => x.name ?? ""}
              controls={false}
            />
            <DataGrid
              id="railway-stream-services"
              label={t("rw.watermark")}
              columns={svcColumns}
              rows={v.services ?? []}
              rowKey={(x) => x.service_id ?? ""}
              controls={false}
            />
          </div>
        )}
      </Loaded>
    </Section>
  );
}

function Deployments({ orgId, install }: { orgId: string; install: string }) {
  const q = useOpQuery<Out<"railway_deployments.list">>("railway_deployments.list", {
    org_id: orgId,
    id: install,
    limit: 20,
  });
  const columns: Column<Deployment>[] = [
    {
      id: "service",
      header: t("rw.service"),
      cell: (d) => d.service ?? <ShortId id={d.service_id} />,
    },
    {
      id: "status",
      header: t("rw.status"),
      className: "w-32",
      cell: (d) => <RailwayStatusBadge status={d.status} />,
    },
    {
      id: "commit",
      header: t("rw.commit"),
      title: (d) => d.commit_message ?? undefined,
      cell: (d) =>
        d.commit_sha ? (
          <span className="flex min-w-0 items-center gap-2">
            <span className="font-mono text-mono">{d.commit_sha.slice(0, 7)}</span>
            <span className="truncate text-muted-foreground">
              {d.commit_message?.split("\n")[0]}
            </span>
          </span>
        ) : (
          "—"
        ),
    },
    { id: "author", header: t("rw.author"), defaultHidden: true, cell: (d) => d.author ?? "—" },
    {
      id: "regions",
      header: t("rw.replicas"),
      numeric: true,
      defaultHidden: true,
      className: "w-24",
      cell: (d) => formatNumber(d.instances?.length ?? 0),
    },
    {
      id: "created",
      header: t("rw.created"),
      className: "hidden w-32 lg:table-cell",
      cell: (d) => <Ago at={d.created_at} />,
    },
  ];
  return (
    <Section title={t("rw.deployments")} variant="bare">
      <DataGrid
        id="railway-deployments"
        label={t("rw.deployments")}
        columns={columns}
        rows={q.isPending ? undefined : (q.data?.deployments ?? [])}
        loading={q.isPending}
        rowKey={(d) => d.id ?? ""}
        empty={t("rw.deployments_empty")}
        controls={false}
      />
    </Section>
  );
}
