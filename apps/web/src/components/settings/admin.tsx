// Instance admin screens (08 §2.5 `/admin*`, §9.4) over admin.health, admin.config, vault.* and plugins.*, plus the
// analytics backend (11 §13: instance.analytics_info and the write freeze).
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import type { ReactNode } from "react";
import { StatusBadge as Status } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { type OpName, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { DIALECT_LABEL, RAW_DIALECTS, type RawDialect } from "@/lib/sql";
import { ConfirmButton, Loaded, Section, StatusBadge, useSave, when } from "./kit";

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

function KeyValues({ label, rows }: { label: string; rows: [string, ReactNode][] }) {
  return (
    <Table aria-label={label}>
      <TableBody>
        {rows.map(([k, v]) => (
          <TableRow key={k}>
            <TableHead scope="row" className="w-56">
              {k}
            </TableHead>
            <TableCell className="font-mono text-xs">{v}</TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
  );
}

export function Nodes({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  return (
    <Loaded q={q}>
      {(h) => (
        <>
          <Section title={t("admin.this_node")} description={h.node?.name}>
            <KeyValues
              label={t("admin.this_node")}
              rows={[
                [t("admin.version"), h.node?.version ?? "—"],
                [t("admin.roles"), (h.node?.roles ?? []).join(", ")],
                [t("admin.failed_roles"), (h.node?.failed_roles ?? []).join(", ") || "—"],
                [t("admin.uptime"), duration(h.node?.uptime_s ?? 0)],
                [t("admin.memory"), bytes(h.node?.memory_bytes ?? 0)],
                [t("admin.processes"), formatNumber(h.node?.processes ?? 0)],
                [t("admin.schedulers"), String(h.node?.schedulers ?? 0)],
                [
                  t("admin.runtime"),
                  `OTP ${h.node?.otp_release ?? ""} · Elixir ${h.node?.elixir ?? ""}`,
                ],
              ]}
            />
          </Section>
          <Section title={t("admin.cluster")} description={t("admin.cluster_body")}>
            <Table aria-label={t("admin.cluster")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("admin.role")}</TableHead>
                  <TableHead>{t("admin.role_nodes")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {Object.entries(h.cluster?.roles ?? {}).map(([role, nodes]) => (
                  <TableRow key={role}>
                    <TableCell className="font-mono">{role}</TableCell>
                    <TableCell className="font-mono text-xs">
                      {nodes.length ? nodes.join(", ") : "—"}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
            <p className="mt-2 text-muted-foreground text-xs">
              {t("admin.cluster_nodes", { nodes: (h.cluster?.nodes ?? []).join(", ") })}
            </p>
          </Section>
        </>
      )}
    </Loaded>
  );
}

export function Health({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  return (
    <Loaded q={q}>
      {(h) => (
        <>
          <Section
            title={t(h.ready ? "admin.ready" : "admin.not_ready")}
            description={t("admin.health_body")}
          >
            <Table aria-label={t("admin.checks")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("admin.check")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                  <TableHead>{t("webhooks.reason")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {Object.entries(h.checks ?? {}).map(([name, status]) => (
                  <TableRow key={name}>
                    <TableCell className="font-mono">{name}</TableCell>
                    <TableCell>
                      <StatusBadge status={status} />
                    </TableCell>
                    <TableCell className="font-mono text-xs">
                      {h.details?.[name] === undefined ? "—" : JSON.stringify(h.details[name])}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </Section>
          <Section title={t("admin.probes")} description={t("admin.probes_body")}>
            <ul className="flex flex-col gap-1 font-mono text-xs">
              {["/_health/live", "/_health/ready", "/metrics", "/_admin/config"].map((p) => (
                <li key={p}>{`http://<node>:${h.node?.admin_port ?? 9090}${p}`}</li>
              ))}
            </ul>
            <p className="mt-2 text-muted-foreground text-xs">{t("admin.metrics_help")}</p>
          </Section>
        </>
      )}
    </Loaded>
  );
}

export function Queues({ orgId }: { orgId: string }) {
  const q = useHealth(orgId);
  const cols = ["available", "scheduled", "executing", "retryable", "discarded"] as const;
  return (
    <Section title={t("admin.queues")} description={t("admin.queues_body")}>
      <Loaded q={q}>
        {(h) => (
          <Table aria-label={t("admin.queues")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("admin.queue")}</TableHead>
                {cols.map((c) => (
                  <TableHead key={c}>{t(`admin.state.${c}`)}</TableHead>
                ))}
              </TableRow>
            </TableHeader>
            <TableBody>
              {(h.queues ?? []).map((row) => (
                <TableRow key={row.queue}>
                  <TableCell className="font-mono">{row.queue}</TableCell>
                  {cols.map((c) => (
                    <TableCell key={c} className="tabular-nums">
                      {formatNumber(row[c] ?? 0)}
                    </TableCell>
                  ))}
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </Loaded>
    </Section>
  );
}

export function InstanceConfig({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["AdminConfigOutput"]>("admin.config", { org_id: orgId });
  return (
    <Section title={t("admin.config")} description={t("admin.config_body")}>
      <Loaded q={q}>
        {(c) => (
          <>
            <KeyValues
              label={t("admin.config")}
              rows={Object.entries(c.config ?? {})
                .sort(([a], [b]) => a.localeCompare(b))
                .map(([k, v]) => [k, typeof v === "string" ? v : JSON.stringify(v)])}
            />
            <details className="mt-4">
              <summary className="cursor-pointer text-sm">{t("admin.env_vars")}</summary>
              <p className="mt-2 font-mono text-xs">{(c.env_vars ?? []).join(" ")}</p>
            </details>
          </>
        )}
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
          <KeyValues
            label={t("admin.vault")}
            rows={[
              [t("admin.backend"), v.backend ?? "—"],
              [t("admin.active_kid"), v.active_kid ?? "—"],
              [t("admin.kms"), v.kms ? `${v.kms.provider} ${v.kms.key}` : "—"],
              [t("admin.rewrap_pending"), formatNumber(v.rewrap_pending ?? 0)],
              [t("admin.unreadable"), formatNumber(v.unreadable ?? 0)],
              [
                t("admin.kids"),
                (v.kids ?? []).map((k) => `${k.kid} (${k.values ?? 0})`).join(", "),
              ],
            ]}
          />
        )}
      </Loaded>
    </Section>
  );
}

export function Plugins({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["PluginsListOutput"]>("plugins.list", { org_id: orgId });
  const reload = useSave("plugins.reload", undefined, t("settings.done"));
  return (
    <Section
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
            <p className="text-muted-foreground text-sm">{t("admin.plugins_off")}</p>
          ) : (
            <Table aria-label={t("admin.plugins")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("admin.app")}</TableHead>
                  <TableHead>{t("admin.version")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                  <TableHead>{t("admin.hooks")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(p.plugins ?? []).map((x) => (
                  <TableRow key={x.path}>
                    <TableCell className="font-mono">{x.app ?? x.path}</TableCell>
                    <TableCell>{x.vsn ?? "—"}</TableCell>
                    <TableCell>
                      <StatusBadge status={x.status === "error" ? "failed" : x.status} />
                      {x.error && <span className="ms-2 text-xs">{x.error}</span>}
                    </TableCell>
                    <TableCell className="tabular-nums">{(x.hooks ?? []).length}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
    </Section>
  );
}

// --- analytics backend (11 §13) ----------------------------------------------------------------------------------

/** The 11 §3.3 capability flags in the plan's order; unknown flags from a newer server follow, sorted. */
const CAPABILITIES = [
  "cluster",
  "native_ttl",
  "insert_dedup",
  "rollups",
  "uniq_state",
  "delete_predicate",
  "update",
  "physical_purge",
  "fold",
  "canon",
  "editor_isolation",
  "server_export",
  "sample",
  "async_query",
];

export const backendLabel = (name: string | undefined) =>
  RAW_DIALECTS.includes(name as RawDialect) ? DIALECT_LABEL[name as RawDialect] : (name ?? "—");

/** A capability value as text: yes/no, a list, or the backend's kind (mv, token, sketch...). */
export function capabilityValue(v: unknown): string {
  if (v === true) return t("admin.yes");
  if (v === false) return t("admin.no");
  if (Array.isArray(v)) return v.length ? v.join(", ") : "—";
  return v == null ? "—" : String(v);
}

export function useAnalyticsInfo(orgId: string) {
  return useOpQuery<Schemas["InstanceAnalyticsInfoOutput"]>(
    "instance.analytics_info",
    { org_id: orgId },
    { staleTime: 0, refetchInterval: 10_000 },
  );
}

// shortcut: analytics.freeze / analytics.unfreeze land with #200; the control shows only when the server says
// `freeze.available`, so these names are not in the generated Op list yet
const FREEZE = "analytics.freeze" as OpName;
const UNFREEZE = "analytics.unfreeze" as OpName;

function FreezeControl({ orgId, frozen }: { orgId: string; frozen: boolean }) {
  const qc = useQueryClient();
  // the info lives under another resource name (`instance.`), so the Ops' own invalidation misses it
  const refresh = () => void qc.invalidateQueries({ queryKey: ["instance.analytics_info"] });
  const freeze = useSave(FREEZE, refresh, t("admin.freeze_done"));
  const unfreeze = useSave(UNFREEZE, refresh, t("admin.unfreeze_done"));
  return frozen ? (
    <ConfirmButton
      variant="outline"
      label={t("admin.unfreeze")}
      title={t("admin.unfreeze")}
      description={t("admin.unfreeze_body")}
      pending={unfreeze.isPending}
      onConfirm={() => unfreeze.mutate({ org_id: orgId })}
    />
  ) : (
    <ConfirmButton
      variant="destructive-outline"
      label={t("admin.freeze")}
      title={t("admin.freeze")}
      description={t("admin.freeze_body")}
      pending={freeze.isPending}
      onConfirm={() => freeze.mutate({ org_id: orgId })}
    />
  );
}

type Info = Schemas["InstanceAnalyticsInfoOutput"];

function FreezeState({ freeze }: { freeze: Info["freeze"] }) {
  if (!freeze?.available)
    return <span className="font-sans text-muted-foreground">{t("admin.freeze_unavailable")}</span>;
  if (!freeze.frozen)
    return <Status className="font-sans" status="active" label={t("admin.writing")} />;
  return (
    <span className="inline-flex flex-wrap items-center gap-2">
      <Status className="font-sans" status="paused" label={t("admin.frozen")} />
      {freeze.since && (
        <span className="font-sans text-meta text-muted-foreground">
          {t("admin.frozen_since", { when: when(freeze.since), by: freeze.by ?? "—" })}
        </span>
      )}
    </span>
  );
}

function infoRows(a: Info, caps: Record<string, unknown>): [string, ReactNode][] {
  const janitor = a.janitor as { last_run_at?: string; deleted?: number } | null | undefined;
  const backup = a.backup as { last_run_at?: string; status?: string } | null | undefined;
  return [
    [
      t("admin.backend"),
      <span key="b" className="inline-flex flex-wrap items-center gap-2">
        <span className="font-sans text-body">{backendLabel(a.backend)}</span>
        <Status
          className="font-sans"
          status={a.reachable ? "ok" : "down"}
          label={t(a.reachable ? "admin.reachable" : "admin.unreachable")}
        />
      </span>,
    ],
    [t("admin.version"), a.version ?? "—"],
    [t("admin.database"), a.database ?? "—"],
    [t("admin.on_this_node"), capabilityValue(!!a.running)],
    [
      t("admin.dialects"),
      (a.dialects ?? []).map((d) => (d === "ketql" ? "KetQL" : backendLabel(d))).join(", "),
    ],
    [t("admin.freeze_state"), <FreezeState key="f" freeze={a.freeze} />],
    // backends without native TTL delete expired rows with the Janitor (11 §3.3)
    ...(caps.native_ttl === true
      ? []
      : [
          [
            t("admin.janitor"),
            janitor?.last_run_at
              ? t("admin.janitor_run", {
                  when: when(janitor.last_run_at),
                  n: formatNumber(janitor.deleted ?? 0),
                })
              : t("admin.never"),
          ] as [string, ReactNode],
        ]),
    [
      t("admin.backup"),
      backup?.last_run_at ? (
        <span key="k" className="inline-flex flex-wrap items-center gap-2">
          {when(backup.last_run_at)}
          {backup.status && <Status className="font-sans" status={backup.status} />}
        </span>
      ) : (
        t("admin.never")
      ),
    ],
  ];
}

function Capabilities({ caps }: { caps: Record<string, unknown> }) {
  const flags = [
    ...CAPABILITIES.filter((k) => k in caps),
    ...Object.keys(caps)
      .filter((k) => !CAPABILITIES.includes(k))
      .sort(),
  ];
  return (
    <div className="flex flex-col gap-2">
      <h3 className="text-section">{t("admin.capabilities")}</h3>
      <Table aria-label={t("admin.capabilities")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("admin.capability")}</TableHead>
            <TableHead>{t("admin.capability_value")}</TableHead>
            <TableHead className="hidden md:table-cell">{t("admin.capability_used_by")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {flags.map((k) => (
            <TableRow key={k}>
              <TableCell className="font-mono text-xs">{k}</TableCell>
              <TableCell className="font-mono text-xs">{capabilityValue(caps[k])}</TableCell>
              <TableCell className="hidden text-muted-foreground md:table-cell">
                {CAPABILITIES.includes(k) ? t(`admin.cap.${k}` as MessageKey) : "—"}
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </div>
  );
}

/** Backend, version, reachability, freeze state, janitor and backup runs, and the capability flags. */
export function AnalyticsBackend({ orgId }: { orgId: string }) {
  const q = useAnalyticsInfo(orgId);
  const freeze = q.data?.freeze;
  return (
    <Section
      title={t("admin.analytics")}
      description={t("admin.analytics_body")}
      actions={
        freeze?.available ? <FreezeControl orgId={orgId} frozen={!!freeze.frozen} /> : undefined
      }
    >
      <Loaded q={q}>
        {(a) => {
          const caps = (a.capabilities ?? {}) as Record<string, unknown>;
          return (
            <div className="flex flex-col gap-6">
              <KeyValues label={t("admin.analytics")} rows={infoRows(a, caps)} />
              <Capabilities caps={caps} />
            </div>
          );
        }}
      </Loaded>
    </Section>
  );
}
