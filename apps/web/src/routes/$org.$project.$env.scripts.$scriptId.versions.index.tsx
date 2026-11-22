// /scripts/$scriptId/versions (08 §2.5): every built version, deploy any ready one, roll back to one, and pick
// two to diff.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { EnvLink, StatusBadge, useBase, When } from "@/components/scripts/parts";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Out, type ScriptVersion, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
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
  const q = useOpQuery<Out<"script_versions.list">>("script_versions.list", {
    project_id: project.id,
    script_id: scriptId,
    limit: 100,
  });
  const [picked, setPicked] = useState<string[]>([]);
  const [deploying, setDeploying] = useState<ScriptVersion | null>(null);
  const rollback = useOpMutation<Out<"scripts.rollback">>("scripts.rollback", {
    onSuccess: async (r) => {
      await invalidateOp(qc, "script_deployments.list");
      if (r.deploy_request?.id)
        void navigate({ href: `${base}/deploy-requests/${r.deploy_request.id}` });
      else toast.success(t("versions.rolled_back", { env: env.name }));
    },
    onError: (e) => toast.error(e),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const versions = q.data?.versions ?? [];
  const live = script.data?.live?.find((d) => d.env_id === env.id && d.track !== "canary");
  const deploy = can(project, "scripts:deploy");

  function toggle(id: string) {
    setPicked((p) => (p.includes(id) ? p.filter((x) => x !== id) : [...p.slice(-1), id]));
  }

  const [older, newer] = [...picked].sort(
    (a, b) =>
      (versions.find((v) => v.id === a)?.number ?? 0) -
      (versions.find((v) => v.id === b)?.number ?? 0),
  );

  return (
    <div className="flex flex-col gap-4 p-6">
      <div className="flex items-center justify-between">
        <p className="text-muted-foreground text-sm">{t("versions.body")}</p>
        <Button
          variant="outline"
          disabled={picked.length !== 2}
          onClick={() =>
            void navigate({
              href: `${base}/scripts/${scriptId}/versions/${newer}?against=${older}`,
            })
          }
        >
          {t("versions.compare")}
        </Button>
      </div>
      {q.isPending ? (
        <Skeleton className="h-40 w-full" />
      ) : versions.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("versions.empty")}</p>
      ) : (
        <Table aria-label={t("scripts.tab_versions")}>
          <TableHeader>
            <TableRow>
              <TableHead className="w-8">
                <span className="sr-only">{t("versions.pick")}</span>
              </TableHead>
              <TableHead>#</TableHead>
              <TableHead>{t("versions.status")}</TableHead>
              <TableHead>{t("versions.message")}</TableHead>
              <TableHead>{t("versions.commit")}</TableHead>
              <TableHead>{t("versions.created")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("versions.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {versions.map((v) => (
              <TableRow key={v.id}>
                <TableCell>
                  <Checkbox
                    checked={picked.includes(v.id ?? "")}
                    onCheckedChange={() => toggle(v.id ?? "")}
                    aria-label={t("versions.pick_n", { n: v.number ?? 0 })}
                  />
                </TableCell>
                <TableCell>
                  <EnvLink to={`/scripts/${scriptId}/versions/${v.id}`}>v{v.number}</EnvLink>
                  {live?.version_id === v.id && (
                    <span className="ms-2 text-success-foreground text-xs">
                      {t("versions.live")}
                    </span>
                  )}
                </TableCell>
                <TableCell>
                  <StatusBadge status={v.status} />
                </TableCell>
                <TableCell className="max-w-80 truncate">{v.message}</TableCell>
                <TableCell>
                  <code className="text-xs">{shortSha(v.git_sha)}</code>
                </TableCell>
                <TableCell>
                  <When at={v.created_at} />
                </TableCell>
                <TableCell className="flex justify-end gap-2">
                  {deploy && v.status === "ready" && live?.version_id !== v.id && (
                    <>
                      <Button size="xs" variant="outline" onClick={() => setDeploying(v)}>
                        {t("versions.deploy")}
                      </Button>
                      {live && (
                        <Button
                          size="xs"
                          variant="outline"
                          loading={rollback.isPending && rollback.variables?.to_version_id === v.id}
                          onClick={() =>
                            rollback.mutate({
                              env_id: env.id,
                              script_id: scriptId,
                              to_version_id: v.id,
                            })
                          }
                        >
                          {t("versions.rollback_to")}
                        </Button>
                      )}
                    </>
                  )}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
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
