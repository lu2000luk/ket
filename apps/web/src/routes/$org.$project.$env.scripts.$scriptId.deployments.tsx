// /scripts/$scriptId/deployments (03 §9.3, §9.5): canary controls (stats vs stable, next auto step, set share,
// promote, roll back), stable rollback, and the deployment history of both tracks in this env.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { Json, StatusBadge, useBase, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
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
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { bpToPercent, type Deployment, formatUs, type Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/deployments")({
  component: Deployments,
});

function Deployments() {
  const { project, env } = Route.useRouteContext();
  const { scriptId } = Route.useParams();
  const stable = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    script_id: scriptId,
    track: "stable",
    limit: 100,
  });
  const canary = useOpQuery<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    script_id: scriptId,
    track: "canary",
    limit: 100,
  });
  const liveCanary = canary.data?.deployments?.find((d) => d.status === "active");
  const liveStable = stable.data?.deployments?.find((d) => d.status === "active");
  const rows = [...(stable.data?.deployments ?? []), ...(canary.data?.deployments ?? [])].sort(
    (a, b) => (b.created_at ?? "").localeCompare(a.created_at ?? ""),
  );
  const deploy = can(project, "scripts:deploy");

  return (
    <div className="flex flex-col gap-4 p-6">
      {liveCanary && <Canary scriptId={scriptId} deploy={deploy} />}
      {liveStable && deploy && <StableControls scriptId={scriptId} />}
      {stable.isError ? (
        <QueryError error={stable.error} retry={() => stable.refetch()} />
      ) : stable.isPending ? (
        <Skeleton className="h-40 w-full" />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("deployments.empty", { env: env.name })}</p>
      ) : (
        <Table aria-label={t("scripts.tab_deployments")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("deployments.created")}</TableHead>
              <TableHead>{t("deployments.track")}</TableHead>
              <TableHead>{t("deployments.status")}</TableHead>
              <TableHead>{t("deployments.version")}</TableHead>
              <TableHead>{t("deployments.rollout")}</TableHead>
              <TableHead>{t("deployments.by")}</TableHead>
              <TableHead>{t("deployments.reason")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((d: Deployment) => (
              <TableRow key={d.id}>
                <TableCell>
                  <When at={d.created_at} />
                </TableCell>
                <TableCell>{d.track}</TableCell>
                <TableCell>
                  <StatusBadge status={d.status} />
                </TableCell>
                <TableCell>
                  <code className="text-xs">{d.version_id}</code>
                </TableCell>
                <TableCell className="tabular-nums">{bpToPercent(d.rollout_bp)} %</TableCell>
                <TableCell className="text-xs">
                  {d.created_by}
                  {d.approved_by && ` · ${t("deployments.approved_by", { who: d.approved_by })}`}
                </TableCell>
                <TableCell className="max-w-64 truncate">{d.reason}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
    </div>
  );
}

function useDeployMutation(name: "scripts.promote" | "scripts.rollback", done: string) {
  const qc = useQueryClient();
  const navigate = useNavigate();
  const base = useBase();
  return useOpMutation<Out<"scripts.rollback">>(name, {
    onSuccess: async (r) => {
      await invalidateOp(qc, "script_deployments.list");
      await invalidateOp(qc, "scripts.get");
      if (r.deploy_request?.id)
        void navigate({ href: `${base}/deploy-requests/${r.deploy_request.id}` });
      else toast.success(done);
    },
    onError: (e) => toast.error(e),
  });
}

function Canary({ scriptId, deploy }: { scriptId: string; deploy: boolean }) {
  const { env } = Route.useRouteContext();
  const q = useOpQuery<Out<"scripts.canary_status">>(
    "scripts.canary_status",
    { env_id: env.id, script_id: scriptId },
    { staleTime: 0, refetchInterval: 15_000 },
  );
  const [percent, setPercent] = useState("");
  const promote = useDeployMutation("scripts.promote", t("canary.promoted"));
  const rollback = useDeployMutation("scripts.rollback", t("canary.rolled_back"));

  if (q.isError) return <QueryError error={q.error} />;
  const c = q.data;
  function step(e: FormEvent) {
    e.preventDefault();
    promote.mutate({
      env_id: env.id,
      script_id: scriptId,
      rollout_bp: Math.round(Number(percent) * 100),
    });
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>
          {t("canary.title", { percent: bpToPercent(c?.deployment?.rollout_bp) })}
        </CardTitle>
        <CardDescription>
          {c ? t("canary.action", { action: c.action ?? "", reason: c.reason ?? "" }) : "…"}
        </CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        <div className="grid grid-cols-2 gap-3">
          {(["stable", "canary"] as const).map((k) => {
            const s = c?.[k];
            return (
              <div key={k} className="rounded-md border p-3 text-sm">
                <p className="font-medium">{t(`canary.${k}`)}</p>
                <p className="font-mono text-muted-foreground text-xs">{s?.version_id ?? "—"}</p>
                <p>
                  {t("canary.stats", {
                    n: formatNumber(s?.n ?? 0),
                    errors: formatNumber(s?.errors ?? 0),
                    rate: ((s?.err ?? 0) * 100).toFixed(2),
                    p99: formatUs(s?.p99_us ?? 0),
                  })}
                </p>
              </div>
            );
          })}
        </div>
        {c?.next_step_at && (
          <p className="text-sm">
            {t("canary.next_step", { percent: bpToPercent(c.next_rollout_bp ?? undefined) })}{" "}
            <When at={c.next_step_at} />
          </p>
        )}
        {c?.policy && (
          <details>
            <summary className="cursor-pointer text-sm">{t("canary.policy")}</summary>
            <Json value={c.policy} />
          </details>
        )}
        {deploy && (
          <div className="flex flex-wrap items-end gap-3">
            <form className="flex items-end gap-2" onSubmit={step}>
              <Field>
                <FieldLabel>{t("canary.set_share")}</FieldLabel>
                <Input
                  type="number"
                  min={0.01}
                  max={99.99}
                  step={0.01}
                  value={percent}
                  onChange={(e) => setPercent(e.target.value)}
                  required
                  className="w-28"
                />
              </Field>
              <Button type="submit" variant="outline" loading={promote.isPending && !!percent}>
                {t("canary.apply")}
              </Button>
            </form>
            <Button
              loading={promote.isPending && !percent}
              onClick={() => promote.mutate({ env_id: env.id, script_id: scriptId })}
            >
              {t("canary.promote")}
            </Button>
            <Button
              variant="destructive-outline"
              loading={rollback.isPending}
              onClick={() =>
                rollback.mutate({ env_id: env.id, script_id: scriptId, track: "canary" })
              }
            >
              {t("canary.rollback")}
            </Button>
          </div>
        )}
      </CardPanel>
    </Card>
  );
}

function StableControls({ scriptId }: { scriptId: string }) {
  const { env } = Route.useRouteContext();
  const rollback = useDeployMutation("scripts.rollback", t("deployments.rolled_back"));
  const [reason, setReason] = useState("");
  return (
    <form
      className="flex items-end gap-2"
      onSubmit={(e) => {
        e.preventDefault();
        rollback.mutate({
          env_id: env.id,
          script_id: scriptId,
          ...(reason ? { reason } : {}),
        });
      }}
    >
      <Field className="w-80">
        <FieldLabel>{t("deployments.rollback_reason")}</FieldLabel>
        <Input value={reason} onChange={(e) => setReason(e.target.value)} />
      </Field>
      <Button type="submit" variant="destructive-outline" loading={rollback.isPending}>
        {t("deployments.rollback")}
      </Button>
    </form>
  );
}
