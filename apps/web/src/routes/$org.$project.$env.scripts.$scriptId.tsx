// /scripts/$scriptId layout (08 §2.5): one header for every sub-page (breadcrumb, name, what runs in this env,
// pause / resume and delete) and the link tabs (editor, versions, deployments, invocations).
import { createFileRoute, Outlet, useNavigate } from "@tanstack/react-router";
import { Copy, MoreHorizontal, Pause, Play, Trash2 } from "lucide-react";
import { useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { copy } from "@/components/git/shared";
import { Page, PageHeader } from "@/components/page";
import { AllCapsBadge, Mono, useBase } from "@/components/scripts/parts";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { bpToPercent } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId")({
  component: ScriptLayout,
});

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

  if (q.isError)
    return (
      <Page>
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      </Page>
    );
  const s = q.data;
  const live = s?.live?.find((d) => d.env_id === env.id && d.track !== "canary");
  const canary = s?.live?.find((d) => d.env_id === env.id && d.track === "canary");
  const href = `${base}/scripts/${scriptId}`;
  const writable = can(project, "scripts:write");

  return (
    <Page className="min-h-full">
      <PageHeader
        breadcrumb={[
          { label: t("scripts.title"), href: `${base}/scripts` },
          { label: s?.name ?? scriptId },
        ]}
        title={s ? s.name : <Skeleton className="h-7 w-48" />}
        description={s?.description ?? undefined}
        meta={
          s && (
            <>
              {s.slug !== slugOf(s.name ?? "") && (
                <Mono className="text-muted-foreground">{s.slug}</Mono>
              )}
              <Badge variant="outline">{s.runtime === "elixir" ? "Elixir" : "JS"}</Badge>
              {live ? (
                <span className="flex min-w-0 items-center gap-1.5">
                  <StatusBadge
                    status={live.status === "active" ? "live" : live.status}
                    label={
                      live.status === "active"
                        ? t("scripts.live_env", { env: env.name })
                        : undefined
                    }
                  />
                  <AllCapsBadge caps={live.granted_caps} />
                </span>
              ) : (
                <StatusBadge
                  tone="neutral"
                  label={t("scripts.not_deployed_in", { env: env.name })}
                />
              )}
              {canary && (
                <StatusBadge
                  status="canary"
                  label={t("scripts.canary_at", { percent: bpToPercent(canary.rollout_bp) })}
                />
              )}
              <CopyIds
                ids={[
                  [t("scripts.script_id"), s.id],
                  [t("scripts.live_version_id"), live?.version_id],
                  [t("scripts.canary_version_id"), canary?.version_id],
                ]}
              />
            </>
          )
        }
        actions={
          s &&
          (can(project, "scripts:deploy") || writable) && (
            <>
              {can(project, "scripts:deploy") &&
                (live?.status === "paused" ? (
                  <Button
                    variant="outline"
                    loading={resume.isPending}
                    onClick={() => resume.mutate({ env_id: env.id, script_id: s.id })}
                  >
                    <Play aria-hidden />
                    {t("scripts.resume")}
                  </Button>
                ) : live ? (
                  <Button
                    variant="outline"
                    loading={pause.isPending}
                    onClick={() => pause.mutate({ env_id: env.id, script_id: s.id })}
                  >
                    <Pause aria-hidden />
                    {t("scripts.pause")}
                  </Button>
                ) : null)}
              {writable && (
                <Menu>
                  <MenuTrigger
                    render={
                      <Button
                        size="icon"
                        variant="ghost"
                        aria-label={t("scripts.more")}
                        title={t("scripts.more")}
                      />
                    }
                  >
                    <MoreHorizontal aria-hidden />
                  </MenuTrigger>
                  <MenuPopup align="end">
                    <MenuItem variant="destructive" onClick={() => setDeleting(true)}>
                      <Trash2 aria-hidden />
                      {t("scripts.delete")}
                    </MenuItem>
                  </MenuPopup>
                </Menu>
              )}
            </>
          )
        }
        tabs={[
          { label: t("scripts.tab_editor"), href, exact: true },
          { label: t("scripts.tab_versions"), href: `${href}/versions` },
          { label: t("scripts.tab_deployments"), href: `${href}/deployments` },
          { label: t("scripts.tab_invocations"), href: `${href}/invocations` },
        ]}
      />
      {s && <AgentChangeLine type="scripts" id={s.id} />}
      <div className="flex min-h-0 min-w-0 flex-1 flex-col">
        <Outlet />
      </div>
      <AlertDialog open={deleting} onOpenChange={setDeleting}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle className="break-words">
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
    </Page>
  );
}

/** The slug a name would get: the slug is only shown when it says something the name does not. */
const slugOf = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");

/** Ids stay out of the header: one copy button lists them, each item copies its id. */
function CopyIds({ ids }: { ids: [string, string | undefined][] }) {
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            size="icon-xs"
            variant="ghost"
            className="text-muted-foreground"
            aria-label={t("scripts.copy_id")}
          />
        }
      >
        <Copy aria-hidden />
      </MenuTrigger>
      <MenuPopup align="start">
        {ids.map(([label, id]) =>
          id ? (
            <MenuItem key={id} onClick={() => void copy(id)}>
              {label}
              <span className="ms-auto ps-4 font-mono text-mono text-muted-foreground">{id}</span>
            </MenuItem>
          ) : null,
        )}
      </MenuPopup>
    </Menu>
  );
}
