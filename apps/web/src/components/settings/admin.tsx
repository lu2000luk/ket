// Instance admin screens (08 §2.5 `/admin*`, §9.4) over admin.health, admin.config, vault.* and plugins.*, plus the
// analytics backend (11 §13: instance.analytics_info and the write freeze).
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { Pencil, Search, TextCursorInput, Trash2, Upload } from "lucide-react";
import { type ReactNode, useRef, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import { EmptyState } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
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
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { type OpName, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { DIALECT_LABEL, RAW_DIALECTS, type RawDialect } from "@/lib/sql";
import {
  CodeBlock,
  ConfirmButton,
  ConfirmDialog,
  Facts,
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  StatusBadge,
  useSave,
  when,
} from "./kit";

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
          </>
        );
      }}
    </Loaded>
  );
}

export function Probes({ orgId }: { orgId: string }) {
  const port = useHealth(orgId).data?.node?.admin_port ?? 9090;
  return (
    <Section title={t("admin.probes")} description={t("admin.probes_body")}>
      <CodeBlock
        label={t("admin.probes")}
        text={["/_health/live", "/_health/ready", "/metrics", "/_admin/config"]
          .map((p) => `http://<node>:${port}${p}`)
          .join("\n")}
      />
      <p className="mt-3 text-meta text-muted-foreground">{t("admin.metrics_help")}</p>
    </Section>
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
            <Section variant="bare" title={t("admin.queues")}>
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

type Setting = NonNullable<Schemas["InstanceSettingsOutput"]["settings"]>[number];

const KINDS = { bool: "bool", integer: "number", list: "lines", enum: "select" } as const;

/** One instance setting as a form field: an env-set one is read-only and names its variable. Exported for tests. */
export function settingField(s: Setting): FieldSpec {
  const source =
    s.source === "env"
      ? t("admin.source_env", { var: s.env_var ?? "" })
      : t(s.source === "instance" ? "admin.source_instance" : "admin.source_default");
  const name = t(`admin.setting.${s.key}` as MessageKey);
  return {
    name: s.key ?? "",
    label: s.unit ? `${name} (${s.unit})` : name,
    kind: KINDS[s.type as keyof typeof KINDS] ?? "text",
    min: s.min ?? undefined,
    max: s.max ?? undefined,
    step: 1,
    nullable: true,
    options: s.options?.map((o) => ({ value: o, label: o })),
    readOnly: s.source === "env",
    help: s.restart ? `${source} · ${t("admin.applies_after_restart")}` : source,
  };
}

export function InstanceSettings({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["InstanceSettingsOutput"]>("instance_settings.get", {
    org_id: orgId,
  });
  const save = useSave("instance_settings.update");
  const restart = useSave("instance.restart", undefined, t("admin.restarting"));
  return (
    <Loaded q={q}>
      {(v) => {
        // the docs settings live on Instance → Docs (30 §14.6)
        const settings = (v.settings ?? []).filter((s) => !s.key?.startsWith("docs_"));
        return (
          <Section
            title={t("admin.instance_values")}
            actions={
              v.restart_allowed && (
                <ConfirmButton
                  label={t("admin.restart")}
                  title={t("admin.restart_title")}
                  description={t("admin.restart_body")}
                  confirmLabel={t("admin.restart")}
                  pending={restart.isPending}
                  onConfirm={() => restart.mutate({ org_id: orgId })}
                />
              )
            }
          >
            <SettingsForm
              // a saved value resets the draft
              key={JSON.stringify(settings)}
              fields={settings.map(settingField)}
              value={Object.fromEntries(settings.map((s) => [s.key, s.value]))}
              pending={save.isPending}
              onSave={(changes) =>
                save.mutate({
                  org_id: orgId,
                  // an emptied list clears back to the default, like an emptied text or number
                  ...Object.fromEntries(
                    Object.entries(changes).map(([k, x]) => [
                      k,
                      Array.isArray(x) && x.length === 0 ? null : x,
                    ]),
                  ),
                })
              }
            />
          </Section>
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
                      className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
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
              <Disclosure title={t("admin.env_vars")}>
                <p className="break-words font-mono text-mono text-muted-foreground">
                  {(c.env_vars ?? []).join(" ")}
                </p>
              </Disclosure>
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
        {(p) => (
          <div className="flex flex-col gap-4">
            {!p.enabled ? (
              <Panel className="p-4 text-body text-muted-foreground">
                {t("admin.plugins_off")}
              </Panel>
            ) : (
              <DataGrid
                label={t("admin.plugins")}
                columns={columns}
                rows={p.plugins ?? []}
                rowKey={(x) => x.path ?? ""}
                controls={false}
                empty={<EmptyState title={t("admin.no_plugins")} />}
              />
            )}
            {p.files_editable && p.dir && <PluginFiles orgId={orgId} />}
          </div>
        )}
      </Loaded>
    </Section>
  );
}

type PluginFile = Schemas["PluginFile"];

/** The .ex/.exs sources of KET_PLUGINS_DIR (KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS). */
export function PluginFiles({ orgId }: { orgId: string }) {
  const q = useOpQuery<Schemas["PluginFilesListOutput"]>("plugin_files.list", { org_id: orgId });
  const put = useSave("plugin_files.put");
  const del = useSave("plugin_files.delete", undefined, t("settings.done"));
  const picker = useRef<HTMLInputElement>(null);
  const [editing, setEditing] = useState<string | null>(null);
  const [renaming, setRenaming] = useState<string | null>(null);
  const [deleting, setDeleting] = useState<string | null>(null);
  const columns: Column<PluginFile>[] = [
    {
      id: "path",
      header: t("admin.file_path"),
      cell: (f) => <span className="font-mono font-normal text-mono">{f.path}</span>,
    },
    {
      id: "size",
      header: t("admin.file_size"),
      numeric: true,
      cell: (f) => formatNumber(f.size ?? 0),
    },
    { id: "modified", header: t("settings.updated"), cell: (f) => when(f.modified_at) },
  ];
  return (
    <>
      <DataGrid
        label={t("admin.plugin_files")}
        columns={columns}
        rows={q.data?.files ?? []}
        loading={q.isPending}
        rowKey={(f) => f.path ?? ""}
        rowActions={(f) => [
          {
            id: "open",
            label: t("settings.edit"),
            icon: <Pencil aria-hidden />,
            onSelect: () => setEditing(f.path ?? null),
          },
          {
            id: "rename",
            label: t("admin.rename"),
            icon: <TextCursorInput aria-hidden />,
            onSelect: () => setRenaming(f.path ?? null),
          },
          {
            id: "delete",
            label: t("settings.delete"),
            icon: <Trash2 aria-hidden />,
            destructive: true,
            confirm: "dialog",
            onSelect: () => setDeleting(f.path ?? null),
          },
        ]}
        onOpen={(f) => setEditing(f.path ?? null)}
        controls={false}
        toolbar={
          <>
            <span className="font-medium text-body">{t("admin.plugin_files")}</span>
            <input
              ref={picker}
              type="file"
              accept=".ex,.exs"
              multiple
              hidden
              onChange={async (e) => {
                for (const file of Array.from(e.target.files ?? []))
                  put.mutate({ org_id: orgId, path: file.name, content: await file.text() });
                e.target.value = "";
              }}
            />
            <Button
              size="sm"
              variant="outline"
              className="ms-auto"
              loading={put.isPending}
              onClick={() => picker.current?.click()}
            >
              <Upload aria-hidden />
              {t("admin.upload")}
            </Button>
          </>
        }
        empty={<EmptyState title={t("admin.no_plugin_files")} />}
      />
      {editing && <EditPluginFile orgId={orgId} path={editing} onClose={() => setEditing(null)} />}
      {renaming && (
        <RenamePluginFile orgId={orgId} path={renaming} onClose={() => setRenaming(null)} />
      )}
      <ConfirmDialog
        open={deleting !== null}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("settings.delete_title", { name: deleting ?? "" })}
        description={t("admin.delete_file_body")}
        confirmLabel={t("settings.delete")}
        pending={del.isPending}
        onConfirm={() => deleting && del.mutate({ org_id: orgId, path: deleting })}
      />
    </>
  );
}

function EditPluginFile({
  orgId,
  path,
  onClose,
}: {
  orgId: string;
  path: string;
  onClose: () => void;
}) {
  const q = useOpQuery<Schemas["PluginFilesGetOutput"]>("plugin_files.get", {
    org_id: orgId,
    path,
  });
  const put = useSave("plugin_files.put", onClose);
  const [text, setText] = useState<string | null>(null);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle className="font-mono">{path}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          <Loaded q={q}>
            {(f) => (
              <Textarea
                aria-label={path}
                className="h-[60vh] font-mono"
                spellCheck={false}
                value={text ?? f.content ?? ""}
                onChange={(e) => setText(e.target.value)}
              />
            )}
          </Loaded>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            loading={put.isPending}
            disabled={text === null}
            onClick={() => put.mutate({ org_id: orgId, path, content: text ?? "" })}
          >
            {t("common.save")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function RenamePluginFile({
  orgId,
  path,
  onClose,
}: {
  orgId: string;
  path: string;
  onClose: () => void;
}) {
  const rename = useSave("plugin_files.rename", onClose);
  const [to, setTo] = useState(path);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            rename.mutate({ org_id: orgId, path, to });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("admin.rename_named", { name: path })}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("admin.file_path")}</FieldLabel>
              <Input className="font-mono" value={to} onChange={(e) => setTo(e.target.value)} />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={rename.isPending} disabled={!to || to === path}>
              {t("admin.rename")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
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
      // its tables take the full row: so does its skeleton
      wide
      title={t("admin.analytics")}
      description={t("admin.analytics_body")}
      actions={
        q.isPending ? (
          <Skeleton className="h-7 w-44" />
        ) : freeze?.available ? (
          <FreezeControl orgId={orgId} frozen={!!freeze.frozen} />
        ) : undefined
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
