// /scripts/$scriptId/versions (08 §2.5): every built version, deploy any ready one, roll back to one, and pick two
// to compare (side by side in the version page).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { GitCompare, Layers, Rocket, Undo2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { Ago, ConfirmDialog, EnvLink, Mono, useBase } from "@/components/scripts/parts";
import { useScript } from "@/components/scripts/use-script";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { invalidateOp, useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type Out, type ScriptVersion, shortSha } from "@/lib/scripts";
import { can, envSwitch } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/versions/")({
  component: Versions,
});

function Versions() {
  const { project, env } = Route.useRouteContext();
  const { scriptId } = Route.useParams();
  const script = useScript();
  const base = useBase();
  const navigate = useNavigate();
  const qc = useQueryClient();
  const q = useOpPages<Out<"script_versions.list">>("script_versions.list", {
    project_id: project.id,
    script_id: scriptId,
    limit: 100,
  });
  const [picked, setPicked] = useState<string[]>([]);
  const [deploying, setDeploying] = useState<ScriptVersion | null>(null);
  const [rollingTo, setRollingTo] = useState<ScriptVersion | null>(null);
  const rollback = useOpMutation<Out<"scripts.rollback">>("scripts.rollback", {
    onSuccess: async (r) => {
      await invalidateOp(qc, "script_deployments.list");
      if (r.deploy_request?.id)
        void navigate({ href: `${base}/deploy-requests/${r.deploy_request.id}` });
      else toast.success(t("versions.rolled_back", { env: env.name }));
    },
    onError: (e) => toast.error(e),
    onSettled: () => setRollingTo(null),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const versions = q.data?.pages.flatMap((p) => p.versions ?? []);
  const live = script.data?.live?.find((d) => d.env_id === env.id && d.track !== "canary");
  const canary = script.data?.live?.find((d) => d.env_id === env.id && d.track === "canary");
  const deploy = can(project, "scripts:deploy");

  function toggle(id: string) {
    setPicked((p) => (p.includes(id) ? p.filter((x) => x !== id) : [...p.slice(-1), id]));
  }

  const [older, newer] = [...picked].sort(
    (a, b) =>
      (versions?.find((v) => v.id === a)?.number ?? 0) -
      (versions?.find((v) => v.id === b)?.number ?? 0),
  );
  const href = (v: ScriptVersion) => `/scripts/${scriptId}/versions/${v.id}`;

  const columns: Column<ScriptVersion>[] = [
    {
      id: "version",
      header: t("deployments.version"),
      title: (v) => v.message ?? undefined,
      cell: (v) => (
        <span className="flex min-w-0 items-center gap-2">
          <EnvLink
            to={href(v)}
            className="shrink-0 rounded-sm font-medium tabular-nums outline-none hover:underline focus-visible:underline"
          >
            v{v.number}
          </EnvLink>
          {live?.version_id === v.id && <StatusBadge status="live" label={t("versions.live")} />}
          {canary?.version_id === v.id && <StatusBadge status="canary" />}
          <span className="min-w-0 truncate font-normal text-muted-foreground">{v.message}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("versions.status"),
      className: "w-28",
      cell: (v) => <StatusBadge status={v.status} />,
    },
    {
      id: "commit",
      header: t("versions.commit"),
      className: "w-24",
      cell: (v) => (
        <Mono className="text-muted-foreground" copy={v.git_sha ?? false}>
          {shortSha(v.git_sha)}
        </Mono>
      ),
    },
    {
      id: "created",
      header: t("versions.created"),
      className: "w-36",
      cell: (v) => <Ago at={v.created_at} className="text-muted-foreground" />,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("versions.actions")}</span>,
      label: t("versions.actions"),
      hideable: false,
      className: "w-52",
      cell: (v) => (
        <div className="flex justify-end gap-1.5">
          {deploy && v.status === "ready" && live?.version_id !== v.id && (
            <Button size="xs" variant="outline" onClick={() => setDeploying(v)}>
              {t("versions.deploy")}
            </Button>
          )}
        </div>
      ),
    },
    {
      id: "pick",
      header: <span className="sr-only">{t("versions.pick")}</span>,
      label: t("versions.pick"),
      hideable: false,
      className: "w-10",
      cell: (v) => (
        <Checkbox
          checked={picked.includes(v.id ?? "")}
          onCheckedChange={() => toggle(v.id ?? "")}
          aria-label={t("versions.pick_n", { n: v.number ?? 0 })}
        />
      ),
    },
  ];

  return (
    <div className="flex flex-col gap-3">
      {versions && versions.length === 0 ? (
        <EmptyState
          icon={<Layers aria-hidden />}
          title={t("versions.empty_title")}
          description={t("versions.empty")}
        />
      ) : (
        <DataGrid
          id="script-versions"
          label={t("scripts.tab_versions")}
          columns={columns}
          rows={versions}
          loading={q.isPending}
          paging={q}
          rowKey={(v) => v.id ?? String(v.number)}
          rowActions={(v) => [
            deploy &&
              v.status === "ready" &&
              live?.version_id !== v.id && {
                id: "deploy",
                label: t("versions.deploy"),
                icon: <Rocket aria-hidden />,
                onSelect: () => setDeploying(v),
              },
            deploy &&
              v.status === "ready" &&
              live?.version_id !== v.id &&
              !!live && {
                id: "rollback",
                label: t("versions.rollback_to"),
                icon: <Undo2 aria-hidden />,
                disabled: rollback.isPending,
                onSelect: () => setRollingTo(v),
              },
          ]}
          onOpen={(v) => void navigate({ href: `${base}${href(v)}` })}
          toolbar={
            <>
              <p className="text-meta text-muted-foreground">
                {picked.length === 2
                  ? t("versions.compare_ready", {
                      from: versions?.find((v) => v.id === older)?.number ?? 0,
                      to: versions?.find((v) => v.id === newer)?.number ?? 0,
                    })
                  : t("versions.body")}
              </p>
              <Button
                size="sm"
                variant="outline"
                className="ms-auto"
                disabled={picked.length !== 2}
                onClick={() =>
                  void navigate({
                    href: `${base}/scripts/${scriptId}/versions/${newer}?against=${older}`,
                  })
                }
              >
                <GitCompare aria-hidden />
                {t("versions.compare")}
              </Button>
            </>
          }
        />
      )}
      <ConfirmDialog
        open={rollingTo !== null}
        onOpenChange={(o) => !o && setRollingTo(null)}
        title={t("versions.confirm_rollback", { n: rollingTo?.number ?? 0, env: env.name })}
        body={t("versions.confirm_rollback_body", { n: rollingTo?.number ?? 0, env: env.name })}
        confirm={t("versions.rollback_to")}
        production={envSwitch(env, "confirm_changes")}
        pending={rollback.isPending}
        onConfirm={() =>
          rollingTo &&
          rollback.mutate({ env_id: env.id, script_id: scriptId, to_version_id: rollingTo.id })
        }
      />
      {script.data && deploying && (
        <DeployDialog
          open
          onOpenChange={(o) => !o && setDeploying(null)}
          script={script.data}
          version={() => Promise.resolve(deploying)}
        />
      )}
    </div>
  );
}
