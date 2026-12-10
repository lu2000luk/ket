// Instance admin › Nodes, "Install KRM on this node" (26 §10, #553, #557): the self-monitor switch for every Ket
// node (and per node), the environment its monitors write into, each node's KRM state, restarts and a link to its
// monitor, and whether KRM binaries download without a key.
import { Link } from "@tanstack/react-router";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Section } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";

type Self = Out<"krm_self.get">;
type SelfNode = NonNullable<Self["nodes"]>[number];
type Settings = Out<"krm_instance_settings.get">;

interface OrgLike {
  id: string;
  slug: string;
  projects: {
    slug: string;
    name: string;
    environments: { id: string; slug: string; name: string; kind?: string | null }[];
  }[];
}

const SELF_TONE: Record<string, Tone> = {
  off: "neutral",
  running: "success",
  backoff: "warning",
  crashed: "error",
  no_binary: "warning",
  error: "error",
  unreachable: "neutral",
};

const AUTO = "";

export function SelfMonitor({ org }: { org: OrgLike }) {
  const q = useOpQuery<Self>("krm_self.get", { org_id: org.id }, { refetchInterval: 10_000 });
  const settings = useOpQuery<Settings>("krm_instance_settings.get", { org_id: org.id });
  const opts = { onError: (e: Error) => toast.error(e) };
  const enable = useOpMutation<Self>("krm_self.enable", opts);
  const disable = useOpMutation<Self>("krm_self.disable", opts);
  const update = useOpMutation<Settings>("krm_instance_settings.update", opts);
  const envs = org.projects.flatMap((p) => p.environments.map((e) => ({ p, e })));
  const at = new Map(envs.map((x) => [x.e.id, x]));
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const s = q.data;
  const busy = enable.isPending || disable.isPending;
  const toggle = (on: boolean, node?: string) =>
    (on ? enable : disable).mutate({ org_id: org.id, ...(node ? { node } : {}) });
  const monitorHref = (n: SelfNode) => {
    const x = at.get(n.env_id ?? "");
    return x && n.monitor_id ? `/${org.slug}/${x.p.slug}/${x.e.slug}/nodes/${n.monitor_id}` : null;
  };
  const columns: Column<SelfNode>[] = [
    {
      id: "node",
      header: t("admin.krm_node"),
      title: (n) => n.node ?? undefined,
      cell: (n) => <span className="font-mono text-mono">{n.hostname || n.node}</span>,
    },
    {
      id: "state",
      header: t("settings.status"),
      className: "w-32",
      cell: (n) => (
        <StatusBadge
          tone={SELF_TONE[n.state ?? ""] ?? "neutral"}
          label={t(`admin.krm_state_${n.state ?? "off"}` as MessageKey)}
          title={n.reason ?? undefined}
        />
      ),
    },
    {
      id: "monitor",
      header: t("admin.krm_monitor"),
      cell: (n) => {
        const href = monitorHref(n);
        return href ? (
          <Link to={href as "/"} className="font-mono text-mono underline-offset-4 hover:underline">
            {n.monitor}
          </Link>
        ) : (
          <span className="text-muted-foreground">—</span>
        );
      },
    },
    {
      id: "restarts",
      header: t("admin.krm_restarts"),
      numeric: true,
      className: "w-24",
      cell: (n) => n.restarts ?? 0,
    },
    {
      id: "pid",
      header: "PID",
      className: "w-24",
      cell: (n) => <span className="font-mono text-mono">{n.os_pid ?? "—"}</span>,
    },
    {
      id: "on",
      header: t("admin.krm_on"),
      className: "w-20",
      cell: (n) => (
        <Switch
          aria-label={t("admin.krm_on_node", { node: n.hostname || n.node || "" })}
          checked={!!n.enabled}
          disabled={busy}
          onCheckedChange={(v) => toggle(v, n.node ?? undefined)}
        />
      ),
    },
  ];
  const effective = at.get(s?.effective_env_id ?? "");
  return (
    <>
      <Section title={t("admin.krm_self")}>
        {!s ? (
          <Skeleton className="h-20 w-full" />
        ) : (
          <div className="flex flex-col gap-4">
            <Label className="flex items-center justify-between gap-4">
              <span className="flex flex-col gap-0.5">
                <span className="font-medium text-body">{t("admin.krm_install")}</span>
                {s.enabled && effective && (
                  <span className="font-normal text-meta text-muted-foreground">
                    {t("admin.krm_writes_to", { env: `${effective.p.name} · ${effective.e.name}` })}
                  </span>
                )}
              </span>
              <Switch checked={!!s.enabled} disabled={busy} onCheckedChange={(v) => toggle(v)} />
            </Label>
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-body">{t("admin.krm_env")}</span>
              <Choice
                label={t("admin.krm_env")}
                value={settings.data?.self_env_id ?? AUTO}
                options={[
                  { value: AUTO, label: t("admin.krm_env_auto") },
                  ...envs.map(({ p, e }) => ({ value: e.id, label: `${p.name} · ${e.name}` })),
                ]}
                onChange={(v) =>
                  update.mutate({ org_id: org.id, self_env_id: v === AUTO ? null : v })
                }
                className="min-w-56"
              />
            </div>
            <Label className="flex items-center justify-between gap-4">
              <span className="font-medium text-body">{t("admin.krm_public_downloads")}</span>
              <Switch
                checked={!!settings.data?.public_downloads}
                disabled={!settings.data || update.isPending}
                onCheckedChange={(v) => update.mutate({ org_id: org.id, public_downloads: v })}
              />
            </Label>
          </div>
        )}
      </Section>
      <Section variant="bare" title={t("admin.krm_nodes")}>
        <DataGrid
          id="admin-krm-nodes"
          label={t("admin.krm_nodes")}
          columns={columns}
          rows={s?.nodes}
          loading={!s}
          rowKey={(n) => n.node ?? ""}
          controls={false}
          empty={<EmptyState variant="no-results" title={t("admin.krm_no_nodes")} />}
        />
      </Section>
    </>
  );
}
