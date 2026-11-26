// Instance admin screens (08 §2.5 `/admin*`, §9.4) over admin.health, admin.config, vault.* and plugins.*.
import type { Schemas } from "@ket/api";
import { Search } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import { EmptyState } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { CodeBlock, ConfirmButton, Facts, Loaded, Section, StatusBadge, useSave } from "./kit";

const bytes = (n: number) => `${formatNumber(Math.round(n / 1048576))} MiB`;

const duration = (s: number) => {
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  return d ? `${d}d ${h}h` : h ? `${h}h ${m}m` : `${m}m`;
};

export function useHealth(orgId: string) {
  // 10 s refresh: the readiness picture of a live instance
  return useOpQuery<Schemas["AdminHealthOutput"]>(
    "admin.health",
    { org_id: orgId },
    { staleTime: 0, refetchInterval: 10_000 },
  );
}

type Health = Schemas["AdminHealthOutput"];

export function Nodes({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  return (
    <Loaded q={q}>
      {(h) => {
        const roles = Object.entries(h.cluster?.roles ?? {});
        const columns: Column<[string, string[]]>[] = [
          {
            id: "role",
            header: t("admin.role"),
            cell: ([role]) => <span className="font-mono font-normal text-mono">{role}</span>,
          },
          {
            id: "state",
            header: t("settings.status"),
            cell: ([role, nodes]) =>
              (h.node?.failed_roles ?? []).includes(role) ? (
                <Status status="failed" label={t("admin.role_failed")} />
              ) : nodes.length ? (
                <Status status="ok" label={t("admin.role_running")} />
              ) : (
                <Status tone="neutral" label={t("admin.role_off")} />
              ),
          },
          {
            id: "nodes",
            header: t("admin.role_nodes"),
            title: ([, nodes]) => nodes.join(", "),
            cell: ([, nodes]) => (
              <span className="font-mono text-mono">{nodes.length ? nodes.join(", ") : "—"}</span>
            ),
          },
        ];
        return (
          <>
            <KpiStrip label={t("admin.this_node")}>
              <KpiCard
                delta={false}
                label={t("admin.uptime")}
                value={h.node?.uptime_s ?? 0}
                format={duration}
                exact={duration}
              />
              <KpiCard
                delta={false}
                label={t("admin.memory")}
                value={h.node?.memory_bytes ?? 0}
                format={bytes}
                exact={bytes}
              />
              <KpiCard delta={false} label={t("admin.processes")} value={h.node?.processes ?? 0} />
              <KpiCard
                delta={false}
                label={t("admin.cluster_size")}
                value={(h.cluster?.nodes ?? []).length || 1}
              />
            </KpiStrip>
            <Section title={t("admin.this_node")} description={h.node?.name}>
              <Facts
                items={[
                  [t("admin.version"), h.node?.version, true],
                  [
                    t("admin.roles"),
                    <span key="r" className="flex flex-wrap gap-1">
                      {(h.node?.roles ?? []).map((r) => (
                        <Badge key={r} variant="outline" className="font-mono">
                          {r}
                        </Badge>
                      ))}
                    </span>,
                  ],
                  [
                    t("admin.failed_roles"),
                    (h.node?.failed_roles ?? []).length ? (
                      <span key="f" className="text-destructive-foreground">
                        {(h.node?.failed_roles ?? []).join(", ")}
                      </span>
                    ) : null,
                  ],
                  [t("admin.schedulers"), String(h.node?.schedulers ?? 0)],
                  [
                    t("admin.runtime"),
                    `OTP ${h.node?.otp_release ?? ""} · Elixir ${h.node?.elixir ?? ""}`,
                    true,
                  ],
                ]}
              />
            </Section>
            <Section
              variant="bare"
              title={t("admin.cluster")}
              description={t("admin.cluster_nodes", {
                nodes: (h.cluster?.nodes ?? []).join(", ") || (h.node?.name ?? ""),
              })}
            >
              <DataGrid
                label={t("admin.cluster")}
                columns={columns}
                rows={roles}
                rowKey={([role]) => role}
                controls={false}
              />
            </Section>
          </>
        );
      }}
    </Loaded>
  );
}

export function Health({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  return (
    <Loaded q={q}>
      {(h) => {
        const checks = Object.entries(h.checks ?? {});
        const failing = checks.filter(([, s]) => s !== "ok").length;
        const columns: Column<[string, string]>[] = [
          {
            id: "check",
            header: t("admin.check"),
            cell: ([name]) => <span className="font-mono font-normal text-mono">{name}</span>,
          },
          {
            id: "status",
            header: t("settings.status"),
            cell: ([, s]) => <StatusBadge status={s} />,
          },
          {
            id: "detail",
            header: t("webhooks.reason"),
            title: ([name]) => detail(h, name),
            className: "max-w-96",
            cell: ([name]) => <span className="font-mono text-mono">{detail(h, name) ?? "—"}</span>,
          },
        ];
        return (
          <>
            <Panel className="flex flex-wrap items-center justify-between gap-4 p-4">
              <div className="flex flex-col gap-1">
                <h2 className="flex items-center gap-2 text-section">
                  <span
                    aria-hidden
                    className={
                      h.ready
                        ? "size-2 rounded-full bg-success"
                        : "size-2 rounded-full bg-destructive"
                    }
                  />
                  {t(h.ready ? "admin.ready" : "admin.not_ready")}
                </h2>
                <span className="text-meta text-muted-foreground">
                  {failing
                    ? t("admin.checks_failing", { n: failing, total: checks.length })
                    : t("admin.checks_ok", { total: checks.length })}
                </span>
              </div>
              <span className="text-meta text-muted-foreground">{t("admin.refresh_10s")}</span>
            </Panel>
            <Section variant="bare" title={t("admin.checks")} description={t("admin.health_body")}>
              <DataGrid
                label={t("admin.checks")}
                columns={columns}
                rows={checks}
                rowKey={([name]) => name}
                controls={false}
              />
            </Section>
            <Section title={t("admin.probes")} description={t("admin.probes_body")}>
              <CodeBlock
                label={t("admin.probes")}
                text={["/_health/live", "/_health/ready", "/metrics", "/_admin/config"]
                  .map((p) => `http://<node>:${h.node?.admin_port ?? 9090}${p}`)
                  .join("\n")}
              />
              <p className="mt-3 text-meta text-muted-foreground">{t("admin.metrics_help")}</p>
            </Section>
          </>
        );
      }}
    </Loaded>
  );
}

/** A check's detail as words: `{"latency_ms":3,"pool":"4/4"}` reads "latency 3 ms, pool 4/4". */
function detail(h: Health, name: string): string | undefined {
  const d: unknown = h.details?.[name];
  if (d === undefined || d === null) return undefined;
  if (typeof d !== "object" || Array.isArray(d))
    return typeof d === "string" ? d : JSON.stringify(d);
  return Object.entries(d)
    .map(([k, v]) => {
      const text = typeof v === "object" ? JSON.stringify(v) : String(v);
      return k.endsWith("_ms")
        ? `${k.slice(0, -3)} ${text} ms`
        : `${k.replaceAll("_", " ")} ${text}`;
    })
    .join(", ");
}

const QUEUE_STATES = ["available", "scheduled", "executing", "retryable", "discarded"] as const;
type QueueRow = NonNullable<Health["queues"]>[number];

export function Queues({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  const columns: Column<QueueRow>[] = [
    {
      id: "queue",
      header: t("admin.queue"),
      cell: (r) => <span className="font-mono font-normal text-mono">{r.queue}</span>,
    },
    ...QUEUE_STATES.map(
      (c): Column<QueueRow> => ({
        id: c,
        header: t(`admin.state.${c}`),
        numeric: true,
        cell: (r) =>
          (r[c] ?? 0) > 0 && (c === "retryable" || c === "discarded") ? (
            <span
              className={
                c === "discarded" ? "text-destructive-foreground" : "text-warning-foreground"
              }
            >
              {formatNumber(r[c] ?? 0)}
            </span>
          ) : (
            formatNumber(r[c] ?? 0)
          ),
      }),
    ),
  ];
  return (
    <Loaded q={q}>
      {(h) => {
        const rows = h.queues ?? [];
        const sum = (c: (typeof QUEUE_STATES)[number]) => rows.reduce((n, r) => n + (r[c] ?? 0), 0);
        return (
          <>
            <KpiStrip label={t("admin.queues")}>
              <KpiCard delta={false} label={t("admin.state.available")} value={sum("available")} />
              <KpiCard delta={false} label={t("admin.state.executing")} value={sum("executing")} />
              <KpiCard delta={false} label={t("admin.state.retryable")} value={sum("retryable")} />
              <KpiCard delta={false} label={t("admin.state.discarded")} value={sum("discarded")} />
            </KpiStrip>
            <Section variant="bare" title={t("admin.queues")} description={t("admin.queues_body")}>
              <DataGrid
                id="admin-queues"
                label={t("admin.queues")}
                columns={columns}
                rows={rows}
                rowKey={(r) => r.queue ?? ""}
                empty={<EmptyState title={t("admin.no_queues")} />}
              />
            </Section>
          </>
        );
      }}
    </Loaded>
  );
}

export function InstanceConfig({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["AdminConfigOutput"]>("admin.config", { org_id: orgId });
  const [filter, setFilter] = useState("");
  const columns: Column<[string, string]>[] = [
    {
      id: "key",
      header: t("admin.setting"),
      className: "w-72 max-w-72",
      cell: ([k]) => <span className="font-mono font-normal text-mono">{k}</span>,
    },
    {
      id: "value",
      header: t("admin.value"),
      title: ([, v]) => v,
      cell: ([, v]) => <span className="font-mono text-mono">{v}</span>,
    },
  ];
  return (
    <Section variant="bare" title={t("admin.config")} description={t("admin.config_body")}>
      <Loaded q={q}>
        {(c) => {
          const rows = Object.entries(c.config ?? {})
            .sort(([a], [b]) => a.localeCompare(b))
            .map(([k, v]): [string, string] => [k, typeof v === "string" ? v : JSON.stringify(v)])
            .filter(
              ([k, v]) => !filter || `${k} ${v}`.toLowerCase().includes(filter.toLowerCase()),
            );
          return (
            <div className="flex flex-col gap-3">
              <DataGrid
                label={t("admin.config")}
                columns={columns}
                rows={rows}
                rowKey={([k]) => k}
                maxHeight="32rem"
                controls={false}
                toolbar={
                  <div className="relative">
                    <Search
                      aria-hidden
                      className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 size-3.5 text-muted-foreground"
                    />
                    <Input
                      size="sm"
                      value={filter}
                      aria-label={t("admin.filter_config")}
                      placeholder={t("admin.filter_config")}
                      className="w-64 ps-7"
                      onChange={(e) => setFilter(e.target.value)}
                    />
                  </div>
                }
              />
              <details className="rounded-xl border bg-card px-4 py-3">
                <summary className="cursor-pointer font-medium text-body">
                  {t("admin.env_vars")}
                </summary>
                <p className="mt-2 break-words font-mono text-mono text-muted-foreground">
                  {(c.env_vars ?? []).join(" ")}
                </p>
              </details>
            </div>
          );
        }}
      </Loaded>
    </Section>
  );
}

export function Vault({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["VaultStatusOutput"]>("vault.status", { org_id: orgId });
  const rewrap = useSave<Schemas["VaultRewrapOutput"]>(
    "vault.rewrap",
    undefined,
    t("settings.done"),
  );
  return (
    <Section
      title={t("admin.vault")}
      description={t("admin.vault_body")}
      actions={
        <ConfirmButton
          variant="outline"
          label={t("admin.rewrap")}
          title={t("admin.rewrap")}
          description={t("admin.rewrap_body")}
          pending={rewrap.isPending}
          onConfirm={() => rewrap.mutate({ org_id: orgId })}
        />
      }
    >
      <Loaded q={q}>
        {(v) => (
          <Facts
            items={[
              [t("admin.backend"), v.backend],
              [t("admin.active_kid"), v.active_kid, true],
              [t("admin.kms"), v.kms ? `${v.kms.provider} ${v.kms.key}` : null, true],
              [t("admin.rewrap_pending"), formatNumber(v.rewrap_pending ?? 0)],
              [
                t("admin.unreadable"),
                (v.unreadable ?? 0) > 0 ? (
                  <Status key="u" tone="error" label={formatNumber(v.unreadable ?? 0)} />
                ) : (
                  "0"
                ),
              ],
              [
                t("admin.kids"),
                (v.kids ?? []).map((k) => `${k.kid} (${formatNumber(k.values ?? 0)})`).join(", "),
                true,
              ],
            ]}
          />
        )}
      </Loaded>
    </Section>
  );
}

type Plugin = NonNullable<Schemas["PluginsListOutput"]["plugins"]>[number];

export function Plugins({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["PluginsListOutput"]>("plugins.list", { org_id: orgId });
  const reload = useSave("plugins.reload", undefined, t("settings.done"));
  const columns: Column<Plugin>[] = [
    {
      id: "app",
      header: t("admin.app"),
      title: (x) => x.path,
      cell: (x) => <span className="font-mono font-normal text-mono">{x.app ?? x.path}</span>,
    },
    { id: "vsn", header: t("admin.version"), cell: (x) => x.vsn ?? "—" },
    {
      id: "status",
      header: t("settings.status"),
      title: (x) => x.error ?? undefined,
      cell: (x) => <StatusBadge status={x.status === "error" ? "failed" : x.status} />,
    },
    {
      id: "hooks",
      header: t("admin.hooks"),
      numeric: true,
      cell: (x) => formatNumber((x.hooks ?? []).length),
    },
  ];
  return (
    <Section
      variant="bare"
      title={t("admin.plugins")}
      description={t("admin.plugins_body")}
      actions={
        <Button
          size="sm"
          variant="outline"
          loading={reload.isPending}
          onClick={() => reload.mutate({ org_id: orgId })}
        >
          {t("admin.reload")}
        </Button>
      }
    >
      <Loaded q={q}>
        {(p) =>
          !p.enabled ? (
            <Panel className="p-4 text-body text-muted-foreground">{t("admin.plugins_off")}</Panel>
          ) : (
            <DataGrid
              label={t("admin.plugins")}
              columns={columns}
              rows={p.plugins ?? []}
              rowKey={(x) => x.path ?? ""}
              controls={false}
              empty={<EmptyState title={t("admin.no_plugins")} />}
            />
          )
        }
      </Loaded>
    </Section>
  );
}
