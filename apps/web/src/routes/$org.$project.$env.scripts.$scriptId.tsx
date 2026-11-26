// /scripts/$scriptId layout (08 §2.5): the script's header, live state in this env, and its sub-pages (editor,
// versions, deployments, invocations).

import { createFileRoute, Link, Outlet, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { Page, StatusBadge, useBase } from "@/components/scripts/parts";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId")({
  component: ScriptLayout,
});

const TABS = [
  { to: "", label: "scripts.tab_editor" },
  { to: "/versions", label: "scripts.tab_versions" },
  { to: "/deployments", label: "scripts.tab_deployments" },
  { to: "/invocations", label: "scripts.tab_invocations" },
] as const;

function ScriptLayout() {
  const { project, env } = Route.useRouteContext();
  const { scriptId } = Route.useParams();
  const base = useBase();
  const q = useScript();
  const navigate = useNavigate();
  const [deleting, setDeleting] = useState(false);
  const pause = useOpMutation("scripts.pause", {
    onSuccess: () => toast.success(t("scripts.paused")),
    onError: (e) => toast.error(e),
  });
  const resume = useOpMutation("scripts.resume", {
    onSuccess: () => toast.success(t("scripts.resumed")),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("scripts.delete", {
    onSuccess: () => {
      toast.success(t("scripts.deleted"));
      void navigate({ href: `${base}/scripts` });
    },
    onError: (e) => toast.error(e),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const s = q.data;
  const live = s?.live?.find((d) => d.env_id === env.id && d.track !== "canary");
  const href = `${base}/scripts/${scriptId}`;

  return (
    <div className="flex h-full flex-col">
      <Page className="gap-3 pb-0">
        <div className="flex flex-wrap items-start justify-between gap-4">
          <div className="min-w-0">
            <h1 className="break-words text-title">
              {s ? s.name : <Skeleton className="h-8 w-48" />}
            </h1>
            <p className="flex flex-wrap items-center gap-2 text-muted-foreground text-sm">
              <code className="break-all">{s?.slug}</code>
              <span>{s?.runtime}</span>
              {live ? (
                <>
                  <StatusBadge status={live.status} />
                  <code className="break-all text-xs">{live.version_id}</code>
                </>
              ) : (
                <span>{t("scripts.not_deployed_in", { env: env.name })}</span>
              )}
            </p>
          </div>
          {s && can(project, "scripts:deploy") && (
            <div className="flex gap-2">
              {live?.status === "paused" ? (
                <Button
                  variant="outline"
                  loading={resume.isPending}
                  onClick={() => resume.mutate({ env_id: env.id, script_id: s.id })}
                >
                  {t("scripts.resume")}
                </Button>
              ) : live ? (
                <Button
                  variant="outline"
                  loading={pause.isPending}
                  onClick={() => pause.mutate({ env_id: env.id, script_id: s.id })}
                >
                  {t("scripts.pause")}
                </Button>
              ) : null}
              {can(project, "scripts:write") && (
                <Button variant="destructive-outline" onClick={() => setDeleting(true)}>
                  {t("scripts.delete")}
                </Button>
              )}
            </div>
          )}
        </div>
        {s && <AgentChangeLine type="scripts" id={s.id} />}
        <nav aria-label={t("scripts.sections")} className="flex gap-1 overflow-x-auto border-b">
          {TABS.map((tab) => (
            <Link
              key={tab.to}
              to={`${href}${tab.to}` as "/"}
              activeOptions={{ exact: tab.to === "", includeSearch: false }}
              className="-mb-px shrink-0 whitespace-nowrap border-transparent border-b-2 px-3 py-2 text-muted-foreground text-sm outline-none transition-colors hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring data-[status=active]:border-primary data-[status=active]:text-foreground"
            >
              {t(tab.label)}
            </Link>
          ))}
        </nav>
      </Page>
      <div className="min-h-0 flex-1">
        <Outlet />
      </div>
      <AlertDialog open={deleting} onOpenChange={setDeleting}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {t("scripts.delete_title", { name: s?.name ?? "" })}
            </AlertDialogTitle>
            <AlertDialogDescription>{t("scripts.delete_body")}</AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={remove.isPending}
              onClick={() => s && remove.mutate({ project_id: project.id, id: s.id })}
            >
              {t("scripts.delete")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}
