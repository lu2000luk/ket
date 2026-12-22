// Flag page chrome (08 §2.5 `/flags/$flagKey`, DESIGN.md "Lists → detail"): breadcrumb back to the list, the name
// with its key, type, locality and version as meta, the kill switch for this env (no dialog, also in production:
// incident speed, 05 §16) as the one primary control, and the sections as link tabs (sub-routes).

import { createFileRoute, Outlet } from "@tanstack/react-router";
import { AgentChangeLine } from "@/components/agent/change-line";
import { LocalityBadge } from "@/components/flags/kex-input";
import { useFlag, useToggle } from "@/components/flags/use-flag";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { Page, PageHeader, type PageTab } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { opQuery, useOpMutation, useOpQuery } from "@/lib/api";
import type { MessageKey } from "@/lib/i18n";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey")({
  loader: ({ context, params }) =>
    context.queryClient.ensureQueryData(
      opQuery(context.api, "flags.get", { env_id: context.env.id, key: params.flagKey }),
    ),
  component: FlagLayout,
});

const SECTIONS: [string, MessageKey][] = [
  ["", "flags.tab_targeting"],
  ["/variants", "flags.tab_variants"],
  ["/overrides", "flags.tab_overrides"],
  ["/explain", "flags.tab_explain"],
  ["/environments", "flags.tab_environments"],
  ["/history", "flags.tab_history"],
  ["/approvals", "flags.tab_approvals"],
  ["/usage", "flags.tab_usage"],
  ["/settings", "flags.tab_settings"],
];

function FlagLayout() {
  const { org, project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const q = useFlag(env.id, flagKey);
  const toggle = useToggle(env.id);
  const setIcon = useOpMutation("flags.update_definition");
  const pending = useOpQuery<{ approval_requests: unknown[] }>("approval_requests.list", {
    env_id: env.id,
    subject: flagKey,
    status: "pending",
    limit: 50,
  });
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;
  const here = `${base}/${encodeURIComponent(flagKey)}`;

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const f = q.data;
  const waiting = pending.data?.approval_requests.length ?? 0;
  const tabs: PageTab[] = SECTIONS.map(([sub, label]) => ({
    label: t(label),
    href: `${here}${sub}`,
    exact: sub === "",
    ...(sub === "/approvals" && waiting > 0 ? { count: waiting } : {}),
  }));

  return (
    <Page>
      <PageHeader
        loading={q.isPending}
        breadcrumb={[
          { label: t("flags.title"), href: base },
          { label: flagKey, icon: f?.icon, kind: "flag" },
        ]}
        icon={
          f && (
            <EntityIconButton
              icon={f.icon}
              kind="flag"
              disabled={!can(project, "flags:write")}
              onChange={(icon) =>
                setIcon.mutateAsync({ project_id: project.id, key: flagKey, icon })
              }
            />
          )
        }
        title={
          f ? (
            <span className="block truncate" title={f.name}>
              {f.name}
            </span>
          ) : (
            <Skeleton className="h-7 w-64" />
          )
        }
        description={
          f?.description ? (
            <span className="whitespace-pre-line break-words">{f.description}</span>
          ) : undefined
        }
        meta={
          <>
            <code className="break-all text-mono text-foreground">{flagKey}</code>
            {f && (
              <>
                <span>{t(`flags.type_${f.value_type}` as MessageKey)}</span>
                <LocalityBadge locality={f.locality} />
                {f.lifecycle === "permanent" && <span>{t("flags.permanent")}</span>}
                {!f.client_visible && <span>{t("flags.server_only")}</span>}
                {f.archived_at && <StatusBadge status="archived" label={t("flags.archived")} />}
                <span className="tabular-nums">{t("flags.version_n", { n: f.version })}</span>
              </>
            )}
          </>
        }
        actions={
          <>
            <OpenInScratchpad kind="flag" id={flagKey} />
            {f && (
              <Label
                className={cn(
                  "flex h-8 shrink-0 cursor-pointer items-center gap-2 rounded-lg border px-3 font-medium text-body",
                  f.enabled ? "border-success/40 bg-success/8" : "bg-card",
                )}
              >
                <Switch
                  checked={f.enabled}
                  disabled={!can(project, "flags:write") || !!f.archived_at || toggle.isPending}
                  onCheckedChange={(enabled) =>
                    toggle.mutate({ env_id: env.id, key: flagKey, enabled })
                  }
                />
                {f.enabled
                  ? t("flags.on_in", { env: env.name })
                  : t("flags.off_in", { env: env.name })}
              </Label>
            )}
          </>
        }
        tabs={tabs}
      />
      {f && <AgentChangeLine type="flags" id={f.id} />}
      {f ? <Outlet /> : <Skeleton className="h-64 w-full" />}
    </Page>
  );
}
