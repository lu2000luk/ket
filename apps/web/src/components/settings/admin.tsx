// Instance admin screens (08 §2.5 `/admin*`, §9.4) over admin.health, admin.config, vault.* and plugins.*.
import type { Schemas } from "@ket/api";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { ConfirmButton, Loaded, Section, StatusBadge, useSave } from "./kit";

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

function KeyValues({ label, rows }: { label: string; rows: [string, string][] }) {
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
