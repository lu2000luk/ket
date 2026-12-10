// Instance settings → Railway, Cluster (27 §12, §13, §24, #575): the discovery strategy and every replica with its
// cluster state, the troubleshooter (`railway_cluster.diagnose`: checks, peers and each replica's DNS and flow logs)
// and the region roles: roles per region, the primary region, the edge preset and the restart, with the node table
// that shows which replicas still run old roles.
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { Ago, Facts, Loaded, Section } from "@/components/settings/kit";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Picker } from "@/components/ui/picker";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { rolesOf, rolesPatch, rolesValue, type Status } from "@/lib/railway";
import { ALL_ROLES, type Replica, regionName, rolesText } from "@/lib/railway-nodes";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { RailwayStatusBadge, Region, ShortId } from "./parts";

type Diagnosis = Out<"railway_cluster.diagnose">;
type Roles = Out<"railway_roles.get">;
type RoleNode = NonNullable<Roles["nodes"]>[number];

const STATE_TONE: Record<string, Tone> = {
  clustered: "success",
  joining: "info",
  not_clustered: "error",
};
const CHECK_TONE: Record<string, Tone> = {
  ok: "success",
  warn: "warning",
  error: "error",
  info: "info",
};
const ms = (n: number | null | undefined) => (n ? new Date(n).toISOString() : null);

export function RailwayCluster({ orgId }: { orgId: string; status: Status }) {
  return (
    <>
      <Replicas orgId={orgId} />
      <Troubleshooter orgId={orgId} />
      <RegionRoles orgId={orgId} />
    </>
  );
}

function Replicas({ orgId }: { orgId: string }) {
  const q = useOpQuery<Out<"railway_replicas.list">>(
    "railway_replicas.list",
    { org_id: orgId, limit: 100 },
    { refetchInterval: 15_000 },
  );
  const items = q.data?.items ?? [];
  const clustered = items.filter((r) => r.state === "clustered").length;
  const columns: Column<Replica>[] = [
    {
      id: "replica",
      header: t("rw.replica"),
      title: (r) => r.replica_id ?? undefined,
      cell: (r) => (
        <TwoLine
          primary={
            <span className="flex min-w-0 items-center gap-2">
              <ShortId id={r.replica_id} />
              {r.self && <Badge variant="secondary">{t("rw.this_node")}</Badge>}
            </span>
          }
          secondary={r.hostname ?? undefined}
        />
      ),
    },
    { id: "region", header: t("rw.region"), cell: (r) => <Region id={r.region} /> },
    {
      id: "node",
      header: t("rw.node"),
      title: (r) => r.node ?? undefined,
      cell: (r) => (r.node ? <span className="font-mono text-mono">{r.node}</span> : "—"),
    },
    {
      id: "state",
      header: t("rw.cluster_state"),
      className: "w-36",
      title: (r) => r.error ?? undefined,
      cell: (r) => (
        <StatusBadge
          tone={STATE_TONE[r.state ?? ""] ?? "neutral"}
          label={r.state ? t(`rw.${r.state}` as MessageKey) : "—"}
        />
      ),
    },
    { id: "roles", header: t("rw.roles"), cell: (r) => rolesText(r.roles ?? []) || "—" },
    {
      id: "railway",
      header: t("rw.instance"),
      className: "w-32",
      cell: (r) => <RailwayStatusBadge status={r.railway_status} />,
    },
    {
      id: "via",
      header: t("rw.found_via"),
      defaultHidden: true,
      cell: (r) => (r.via ?? []).join(", ") || "—",
    },
    {
      id: "address",
      header: t("rw.address"),
      defaultHidden: true,
      cell: (r) => (r.address ? <span className="font-mono text-mono">{r.address}</span> : "—"),
    },
  ];
  return (
    <Section title={t("rw.cluster")} variant="bare">
      <div className="flex flex-col gap-4">
        <Loaded q={q} rows={2}>
          {(v) => (
            <Facts
              items={[
                [
                  t("rw.strategy"),
                  v.strategy_note ? `${v.strategy} · ${v.strategy_note}` : v.strategy,
                  true,
                ],
                [
                  t("rw.clustered"),
                  t("rw.total_of", { n: formatNumber(clustered), max: formatNumber(items.length) }),
                ],
                [t("rw.last_poll"), <Ago key="p" at={ms(v.polled_at)} />],
              ]}
            />
          )}
        </Loaded>
        <DataGrid
          id="railway-replicas"
          label={t("rw.replicas")}
          columns={columns}
          rows={q.isPending ? undefined : items}
          loading={q.isPending}
          rowKey={(r) => r.replica_id ?? r.node ?? ""}
          lines={2}
          maxHeight="32rem"
          empty={t("rw.replicas_empty")}
        />
      </div>
    </Section>
  );
}

function Troubleshooter({ orgId }: { orgId: string }) {
  const run = useOpMutation<Diagnosis>("railway_cluster.diagnose", {
    onError: (e) => toast.error(e),
  });
  const d = run.data;
  return (
    <Section
      title={t("rw.troubleshoot")}
      wide
      actions={
        <Button
          size="sm"
          variant="outline"
          loading={run.isPending}
          onClick={() => run.mutate({ org_id: orgId })}
        >
          {run.isPending ? t("rw.diagnosing") : t("rw.diagnose")}
        </Button>
      }
    >
      {!d ? (
        <p className="text-muted-foreground text-sm">{t("rw.diagnose_hint")}</p>
      ) : (
        <div className="flex flex-col gap-4">
          {d.api_error && (
            <Alert variant="warning">
              <AlertDescription>{t("rw.api_error", { error: d.api_error })}</AlertDescription>
            </Alert>
          )}
          <ul className="flex flex-col divide-y divide-border">
            {(d.checks ?? []).map((c) => (
              <li key={c.check} className="flex items-start gap-3 py-2">
                <StatusBadge
                  tone={CHECK_TONE[c.status ?? ""] ?? "neutral"}
                  status={c.status ?? "info"}
                />
                <div className="min-w-0">
                  <div className="font-medium text-sm">{c.check}</div>
                  {c.detail && (
                    <div className="break-words text-muted-foreground text-sm">{c.detail}</div>
                  )}
                </div>
              </li>
            ))}
          </ul>
          {(d.peers ?? []).some((p) => p.error) && (
            <Facts
              items={(d.peers ?? [])
                .filter((p) => p.error)
                .map(
                  (p) =>
                    [p.node ?? p.address ?? "—", p.error ?? "", true] as [string, string, boolean],
                )}
            />
          )}
          {(d.replicas ?? [])
            .filter((r) => !r.clustered)
            .map((r) => (
              <Disclosure
                key={r.id}
                title={
                  <span className="flex min-w-0 items-center gap-2">
                    <ShortId id={r.id} />
                    <span>{regionName(r.region ?? "")}</span>
                    <StatusBadge tone="error" label={t("rw.not_clustered")} />
                  </span>
                }
              >
                <div className="flex flex-col gap-3">
                  {r.logs_error && (
                    <p className="text-muted-foreground text-sm">
                      {t("rw.logs_error", { error: r.logs_error })}
                    </p>
                  )}
                  {(r.dns_logs ?? []).length > 0 && (
                    <JsonInspector label={t("rw.dns_logs")} value={r.dns_logs} maxHeight="16rem" />
                  )}
                  {(r.flow_logs ?? []).length > 0 && (
                    <JsonInspector
                      label={t("rw.flow_logs")}
                      value={r.flow_logs}
                      maxHeight="16rem"
                    />
                  )}
                </div>
              </Disclosure>
            ))}
        </div>
      )}
    </Section>
  );
}

function RegionRoles({ orgId }: { orgId: string }) {
  const q = useOpQuery<Roles>("railway_roles.get", { org_id: orgId });
  return (
    <Section title={t("rw.region_roles")} variant="bare">
      <Loaded q={q}>
        {(v) => <RolesEditor key={JSON.stringify(v.region_roles)} orgId={orgId} view={v} />}
      </Loaded>
    </Section>
  );
}

function RolesEditor({ orgId, view: v }: { orgId: string; view: Roles }) {
  const stored = (v.region_roles ?? {}) as Record<string, string>;
  const regions = [
    ...new Set([
      ...(v.placement ?? []).map((p) => p.region ?? ""),
      ...Object.keys(stored),
      ...(v.this_node?.region ? [v.this_node.region] : []),
    ]),
  ]
    .filter(Boolean)
    .sort((a, b) => regionName(a).localeCompare(regionName(b)));
  const nodesIn = new Map((v.placement ?? []).map((p) => [p.region ?? "", p.nodes ?? 0]));
  const [edited, setEdited] = useState<Record<string, string>>(() =>
    Object.fromEntries(regions.map((r) => [r, stored[r] ?? "all"])),
  );
  const [primary, setPrimary] = useState(v.primary_region ?? "");
  const [restart, setRestart] = useState(false);
  const save = useOpMutation<Out<"railway_roles.update">>("railway_roles.update", {
    onSuccess: (r) => toast.success(r.restart ? t("rw.restart_requested") : t("rw.roles_saved")),
    onError: (e) => toast.error(e),
  });
  const patch = rolesPatch(stored, edited);
  const dirty = Object.keys(patch).length > 0 || primary !== (v.primary_region ?? "");
  const edge = (v.presets ?? []).find((p) => p.id === "edge");
  const nodeColumns: Column<RoleNode>[] = [
    {
      id: "node",
      header: t("rw.node"),
      title: (n) => n.node ?? undefined,
      cell: (n) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate font-mono text-mono">
            {n.node ?? <ShortId id={n.replica_id} />}
          </span>
          {n.self && <Badge variant="secondary">{t("rw.this_node")}</Badge>}
        </span>
      ),
    },
    { id: "region", header: t("rw.region"), cell: (n) => <Region id={n.region} /> },
    { id: "roles", header: t("rw.roles"), cell: (n) => rolesText(n.roles ?? []) || "—" },
    {
      id: "expected",
      header: t("rw.expected_roles"),
      cell: (n) =>
        n.restart_needed ? (
          <span className="flex min-w-0 items-center gap-2">
            <StatusBadge tone="warning" label={t("rw.restart_needed")} />
            <span className="truncate">{rolesText(n.expected_roles ?? [])}</span>
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "source",
      header: t("rw.source"),
      defaultHidden: true,
      cell: (n) => (n.roles_source ? t(`rw.source.${n.roles_source}` as MessageKey) : "—"),
    },
  ];
  return (
    <div className="flex flex-col gap-4">
      {(v.warnings ?? []).map((w) => (
        <Alert key={`${w.region}-${w.message}`} variant="warning">
          <AlertDescription>
            {w.region ? `${regionName(w.region)}: ` : ""}
            {w.message}
          </AlertDescription>
        </Alert>
      ))}
      <div className="overflow-hidden rounded-lg border border-border">
        <table className="w-full text-sm">
          <caption className="sr-only">{t("rw.region_roles")}</caption>
          <thead className="bg-muted/40 text-left text-meta text-muted-foreground">
            <tr>
              <th className="px-3 py-2 font-medium">{t("rw.region")}</th>
              <th className="w-20 px-3 py-2 text-right font-medium">{t("rw.nodes_here")}</th>
              <th className="px-3 py-2 font-medium">{t("rw.roles")}</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-border">
            {regions.map((r) => (
              <tr key={r}>
                <td className="px-3 py-2">
                  <span className="flex min-w-0 flex-wrap items-center gap-2">
                    <Region id={r} />
                    {r === primary && <Badge variant="secondary">{t("rw.primary")}</Badge>}
                  </span>
                </td>
                <td className="px-3 py-2 text-right tabular-nums">
                  {formatNumber(nodesIn.get(r) ?? 0)}
                </td>
                <td className="px-3 py-2">
                  <Picker
                    multiple
                    size="sm"
                    className="w-full max-w-80"
                    label={`${t("rw.roles")} · ${regionName(r)}`}
                    placeholder={t("rw.all_roles")}
                    options={ALL_ROLES.map((x) => ({ value: x, label: x }))}
                    value={
                      rolesOf(edited[r], ALL_ROLES).length === ALL_ROLES.length
                        ? []
                        : rolesOf(edited[r], ALL_ROLES)
                    }
                    onChange={(xs) => setEdited((e) => ({ ...e, [r]: rolesValue(xs, ALL_ROLES) }))}
                  />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div className="flex flex-wrap items-end gap-x-6 gap-y-3">
        <Field className="w-fit">
          <FieldLabel>{t("rw.primary_region")}</FieldLabel>
          <Choice
            label={t("rw.primary_region")}
            value={primary}
            options={regions.map((r) => ({
              value: r,
              label:
                r === v.this_node?.region
                  ? t("rw.this_replica", { region: regionName(r) })
                  : regionName(r),
            }))}
            onChange={setPrimary}
          />
        </Field>
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
        <label className="flex items-center gap-2 text-sm">
          <Checkbox checked={restart} onCheckedChange={(c) => setRestart(!!c)} />
          <span>{t("rw.restart_now")}</span>
        </label>
        <div className="ms-auto flex flex-wrap gap-2">
          {edge && (
            <Button
              size="sm"
              variant="outline"
              title={edge.description ?? undefined}
              disabled={save.isPending}
              onClick={() =>
                save.mutate({
                  org_id: orgId,
                  preset: "edge",
                  ...(primary ? { primary_region: primary } : {}),
                  restart,
                })
              }
            >
              {t("rw.edge_preset")}
            </Button>
          )}
          <Button
            size="sm"
            disabled={!dirty}
            loading={save.isPending}
            onClick={() =>
              save.mutate({
                org_id: orgId,
                ...(Object.keys(patch).length > 0 ? { region_roles: patch } : {}),
                ...(primary !== (v.primary_region ?? "") ? { primary_region: primary } : {}),
                restart,
              })
            }
          >
            {t("common.save")}
          </Button>
        </div>
      </div>
      <p className="text-meta text-muted-foreground">
        {t("rw.primary_hint")} {t("rw.restart_hint")}
      </p>
      <DataGrid
        id="railway-role-nodes"
        label={t("rw.nodes_here")}
        columns={nodeColumns}
        rows={v.nodes ?? []}
        rowKey={(n) => n.node ?? n.replica_id ?? ""}
        controls={false}
      />
    </div>
  );
}
