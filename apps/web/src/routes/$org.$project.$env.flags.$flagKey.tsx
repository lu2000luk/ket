// Flag page chrome (08 §2.5 `/flags/$flagKey`): name, key, type and locality, the kill switch for this env (no
// dialog, also in production: incident speed, 05 §16), and the sections as sub-routes.

import { createFileRoute, Link, Outlet } from "@tanstack/react-router";
import { ChevronLeft } from "lucide-react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { LocalityBadge } from "@/components/flags/kex-input";
import { useFlag, useToggle } from "@/components/flags/use-flag";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { opQuery } from "@/lib/api";
import type { MessageKey } from "@/lib/i18n";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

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
  ["/explain", "flags.tab_explain"],
  ["/environments", "flags.tab_environments"],
  ["/history", "flags.tab_history"],
  ["/usage", "flags.tab_usage"],
  ["/settings", "flags.tab_settings"],
];

function FlagLayout() {
  const { org, project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const q = useFlag(env.id, flagKey);
  const toggle = useToggle(env.id);
  const base = `/${org.slug}/${project.slug}/${env.slug}/flags`;

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const f = q.data;

  return (
    <div className="flex min-w-0 flex-col gap-4 p-4 sm:p-6">
      <Link
        to={base as "/"}
        className="flex items-center gap-1 text-muted-foreground text-sm hover:underline"
      >
        <ChevronLeft aria-hidden className="size-4" />
        {t("flags.title")}
      </Link>
      <header className="flex flex-wrap items-start gap-4">
        <div className="flex min-w-0 flex-col gap-1">
          <h1 className="truncate text-title" title={f?.name}>
            {f ? f.name : <Skeleton className="h-8 w-64" />}
          </h1>
          <div className="flex flex-wrap items-center gap-2 text-sm">
            <code className="break-all font-mono">{flagKey}</code>
            {f && (
              <>
                <Badge variant="outline">{t(`flags.type_${f.value_type}` as MessageKey)}</Badge>
                <LocalityBadge locality={f.locality} />
                {f.lifecycle === "permanent" && (
                  <Badge variant="secondary">{t("flags.permanent")}</Badge>
                )}
                {f.archived_at && <Badge variant="warning">{t("flags.archived")}</Badge>}
                {!f.client_visible && <Badge variant="secondary">{t("flags.server_only")}</Badge>}
                <span className="text-muted-foreground">
                  {t("flags.version_n", { n: f.version })}
                </span>
              </>
            )}
          </div>
          {f?.description && (
            <p className="whitespace-pre-line break-words text-muted-foreground text-sm">
              {f.description}
            </p>
          )}
        </div>
        <div className="ms-auto flex flex-wrap items-center gap-2">
          <OpenInScratchpad kind="flag" id={flagKey} />
          {f && (
            <Label className="flex shrink-0 items-center gap-2 rounded-lg border px-3 py-2">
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
        </div>
      </header>
      {f && <AgentChangeLine type="flags" id={f.id} />}
      <nav aria-label={t("flags.sections")} className="flex gap-1 overflow-x-auto border-b">
        {SECTIONS.map(([sub, label]) => (
          <Link
            key={sub}
            to={`${base}/${encodeURIComponent(flagKey)}${sub}` as "/"}
            activeOptions={{ exact: true }}
            className="-mb-px shrink-0 whitespace-nowrap border-transparent border-b-2 px-3 py-2 text-muted-foreground text-sm outline-none transition-colors hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
            activeProps={{ className: "border-primary! text-foreground!", "aria-current": "page" }}
          >
            {t(label)}
          </Link>
        ))}
      </nav>
      {f ? <Outlet /> : <Skeleton className="h-64 w-full" />}
    </div>
  );
}
