// /scripts/$scriptId/deployments (03 §9.3, §9.5): what serves in this env now (stable, and a canary with its share,
// stats against stable, next automatic step, set share / promote / roll back), stable rollback, and the deployment
// history of both tracks.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Rocket, Undo2 } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Panel, Section } from "@/components/page";
import { Ago, ConfirmDialog, Json, Mono, useBase } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { bpToPercent, type Deployment, formatUs, type Out } from "@/lib/scripts";
import { can, envSwitch } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/deployments")({
  component: Deployments,
});

function Deployments() {
  const { project, env } = Route.useRouteContext();
  const { scriptId } = Route.useParams();
  const base = useBase();
  const stable = useOpAll<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    script_id: scriptId,
    track: "stable",
    limit: 100,
  });
  const canary = useOpAll<Out<"script_deployments.list">>("script_deployments.list", {
    env_id: env.id,
    script_id: scriptId,
    track: "canary",
    limit: 100,
  });
  const liveCanary = canary.data?.deployments?.find((d) => d.status === "active");
  const liveStable = stable.data?.deployments?.find(
    (d) => d.status === "active" || d.status === "paused",
  );
  const rows =
    stable.data &&
    [...(stable.data.deployments ?? []), ...(canary.data?.deployments ?? [])].sort((a, b) =>
      (b.created_at ?? "").localeCompare(a.created_at ?? ""),
    );
  const deploy = can(project, "scripts:deploy");

  const columns: Column<Deployment>[] = [
    {
      id: "version",
      header: t("deployments.version"),
      title: (d) => [d.version_id, d.reason].filter(Boolean).join(" · "),
      cell: (d) => (
        <span className="flex min-w-0 flex-col">
          <Mono>{d.version_id}</Mono>
          <span className="truncate font-normal text-meta text-muted-foreground">
            {d.reason ?? "—"}
          </span>
        </span>
      ),
    },
    {
      id: "track",
      header: t("deployments.track"),
      className: "w-24",
      cell: (d) => (
        <span className={cn(d.track === "canary" && "text-info-foreground")}>
          {d.track === "canary" ? t("canary.canary") : t("canary.stable")}
        </span>
      ),
    },
    {
      id: "status",
      header: t("deployments.status"),
      className: "w-32",
      cell: (d) => <StatusBadge status={d.status} />,
    },
    {
      id: "rollout",
      header: t("deployments.rollout"),
      unit: "%",
      numeric: true,
      className: "w-28",
      cell: (d) => bpToPercent(d.rollout_bp),
    },
    {
      id: "by",
      header: t("deployments.by"),
      className: "w-52",
      title: (d) =>
        [d.created_by, d.approved_by && t("deployments.approved_by", { who: d.approved_by })]
          .filter(Boolean)
          .join(" · "),
      cell: (d) => <span className="text-muted-foreground">{d.created_by}</span>,
    },
    {
      id: "created",
      header: t("deployments.created"),
      className: "w-36",
      cell: (d) => <Ago at={d.created_at} className="text-muted-foreground" />,
    },
  ];

  // what serves comes above the history: wait for both instead of pushing the table down
  if (stable.isPending || canary.isPending)
    return (
      <div className="flex flex-col gap-8" aria-busy="true">
        <Skeleton className="h-72 w-full" />
        <Skeleton className="h-64 w-full" />
      </div>
    );

  return (
    <div className="shows-in-order flex flex-col gap-8">
      {canary.isError && (
        <QueryError error={canary.error} retry={() => canary.refetch()} className="" />
      )}
      {(liveStable || liveCanary) && (
        <Section title={t("deployments.serving", { env: env.name })}>
          <div className="grid min-w-0 gap-4 xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]">
            {liveStable && (
              <StablePanel scriptId={scriptId} deployment={liveStable} deploy={deploy} />
            )}
            {liveCanary && <Canary scriptId={scriptId} deploy={deploy} />}
          </div>
        </Section>
      )}
      <Section title={t("deployments.history")}>
        {stable.isError ? (
          <QueryError error={stable.error} retry={() => stable.refetch()} className="" />
        ) : rows && rows.length === 0 ? (
          <EmptyState
            icon={<Rocket aria-hidden />}
            title={t("deployments.empty", { env: env.name })}
            description={t("deployments.empty_body")}
            action={
              <Button variant="outline" render={<Link to={`${base}/scripts/${scriptId}` as "/"} />}>
                {t("deployments.open_editor")}
              </Button>
            }
          />
        ) : (
          <DataGrid
            id="script-deployments"
            label={t("scripts.tab_deployments")}
            columns={columns}
            rows={rows}
            loading={stable.isPending}
            rowKey={(d) => d.id ?? `${d.track}-${d.created_at}`}
          />
        )}
      </Section>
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

function PanelHead({ title, children }: { title: ReactNode; children?: ReactNode }) {
  return (
    <div className="flex min-h-11 flex-wrap items-center gap-2 border-b px-4 py-2">
      <h3 className="text-section">{title}</h3>
      {children}
    </div>
  );
}

function StablePanel({
  scriptId,
  deployment,
  deploy,
}: {
  scriptId: string;
  deployment: Deployment;
  deploy: boolean;
}) {
  const { env } = Route.useRouteContext();
  const rollback = useDeployMutation("scripts.rollback", t("deployments.rolled_back"));
  const [reason, setReason] = useState("");
  const [confirming, setConfirming] = useState(false);
  return (
    <Panel className="flex min-w-0 flex-col">
      <PanelHead title={t("canary.stable")}>
        <StatusBadge
          status={deployment.status === "active" ? "live" : deployment.status}
          label={deployment.status === "active" ? t("scripts.state_live") : undefined}
        />
      </PanelHead>
      <dl className="grid grid-cols-2 gap-x-4 gap-y-3 px-4 py-3">
        <div className="col-span-2 flex min-w-0 flex-col gap-0.5">
          <dt className="text-meta text-muted-foreground">{t("deployments.version")}</dt>
          <dd className="min-w-0">
            <Mono>{deployment.version_id}</Mono>
          </dd>
        </div>
        <div className="flex min-w-0 flex-col gap-0.5">
          <dt className="text-meta text-muted-foreground">{t("deployments.since")}</dt>
          <dd>
            <Ago at={deployment.created_at} />
          </dd>
        </div>
        <div className="flex min-w-0 flex-col gap-0.5">
          <dt className="text-meta text-muted-foreground">{t("deployments.by")}</dt>
          <dd className="truncate" title={deployment.created_by}>
            {deployment.created_by ?? "—"}
          </dd>
        </div>
        {deployment.reason && (
          <div className="col-span-2 flex min-w-0 flex-col gap-0.5">
            <dt className="text-meta text-muted-foreground">{t("deployments.reason")}</dt>
            <dd className="break-words">{deployment.reason}</dd>
          </div>
        )}
      </dl>
      {deploy && (
        <form
          className="mt-auto flex flex-wrap items-end gap-2 border-t px-4 py-3"
          onSubmit={(e) => {
            e.preventDefault();
            setConfirming(true);
          }}
        >
          <Field className="min-w-0 flex-1 basis-48">
            <FieldLabel>{t("deployments.rollback_reason")}</FieldLabel>
            <Input
              size="sm"
              value={reason}
              onChange={(e) => setReason(e.target.value)}
              placeholder={t("deployments.rollback_placeholder")}
            />
          </Field>
          <Button
            type="submit"
            size="sm"
            variant="destructive-outline"
            loading={rollback.isPending}
          >
            <Undo2 aria-hidden />
            {t("deployments.rollback")}
          </Button>
          <ConfirmDialog
            open={confirming}
            onOpenChange={setConfirming}
            title={t("deployments.confirm_rollback", { env: env.name })}
            body={t("deployments.confirm_rollback_body")}
            confirm={t("deployments.rollback")}
            production={envSwitch(env, "confirm_changes")}
            pending={rollback.isPending}
            onConfirm={() =>
              rollback.mutate(
                { env_id: env.id, script_id: scriptId, ...(reason ? { reason } : {}) },
                { onSettled: () => setConfirming(false) },
              )
            }
          />
        </form>
      )}
    </Panel>
  );
}

function Canary({ scriptId, deploy }: { scriptId: string; deploy: boolean }) {
  const { env } = Route.useRouteContext();
  const production = envSwitch(env, "confirm_changes");
  const q = useOpQuery<Out<"scripts.canary_status">>(
    "scripts.canary_status",
    { env_id: env.id, script_id: scriptId },
    { staleTime: 0, refetchInterval: 15_000 },
  );
  const [percent, setPercent] = useState("");
  const promote = useDeployMutation("scripts.promote", t("canary.promoted"));
  const rollback = useDeployMutation("scripts.rollback", t("canary.rolled_back"));
  const [confirm, setConfirm] = useState<"share" | "promote" | "rollback" | null>(null);
  const busy = promote.isPending || rollback.isPending;

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const c = q.data;
  const share = bpToPercent(c?.deployment?.rollout_bp);
  function step(e: FormEvent) {
    e.preventDefault();
    setConfirm("share");
  }
  function run() {
    const close = { onSettled: () => setConfirm(null) };
    if (confirm === "rollback")
      rollback.mutate({ env_id: env.id, script_id: scriptId, track: "canary" }, close);
    else
      promote.mutate(
        {
          env_id: env.id,
          script_id: scriptId,
          ...(confirm === "share" ? { rollout_bp: Math.round(Number(percent) * 100) } : {}),
        },
        close,
      );
  }
  const worse = (k: "err" | "p99_us") =>
    !!c?.canary && !!c?.stable && Number(c.canary[k] ?? 0) > Number(c.stable[k] ?? 0) * 1.1;
  const metrics: {
    label: string;
    value: (s: NonNullable<typeof c>["stable"]) => string;
    bad?: boolean;
  }[] = [
    { label: t("canary.invocations"), value: (s) => formatNumber(s?.n ?? 0) },
    { label: t("canary.errors"), value: (s) => formatNumber(s?.errors ?? 0) },
    {
      label: t("canary.error_rate"),
      value: (s) => `${((s?.err ?? 0) * 100).toFixed(2)} %`,
      bad: worse("err"),
    },
    { label: "p99", value: (s) => formatUs(s?.p99_us ?? 0), bad: worse("p99_us") },
  ];

  return (
    <Panel className="flex min-w-0 flex-col">
      <PanelHead title={t("canary.title", { percent: share })}>
        {c && (
          <StatusBadge
            tone={c.action === "rollback" ? "error" : c.action === "hold" ? "neutral" : "info"}
            label={
              c.action === "step"
                ? t("canary.next_action_step", {
                    percent: bpToPercent(c.next_rollout_bp ?? undefined),
                  })
                : t(`canary.next_action_${c.action ?? "hold"}`)
            }
          />
        )}
      </PanelHead>
      <div className="flex flex-col gap-4 px-4 py-3">
        <div className="flex flex-col gap-1.5">
          {/* biome-ignore lint/a11y/useSemanticElements: a native <meter> cannot take the token colors across browsers */}
          <div
            role="meter"
            aria-label={t("canary.share")}
            aria-valuenow={share}
            aria-valuemin={0}
            aria-valuemax={100}
            className="h-1.5 overflow-hidden rounded-full bg-muted"
          >
            <div className="h-full rounded-full bg-info" style={{ width: `${share}%` }} />
          </div>
          <p className="flex flex-wrap justify-between gap-2 text-meta text-muted-foreground">
            <span>{c?.reason || t("canary.action", { action: c?.action ?? "", reason: "" })}</span>
            {c?.next_step_at && (
              <span>
                {t("canary.next_step", { percent: bpToPercent(c.next_rollout_bp ?? undefined) })}{" "}
                <Ago at={c.next_step_at} />
              </span>
            )}
          </p>
        </div>
        {!c ? (
          <Skeleton className="h-28 w-full" />
        ) : (
          <table className="w-full border-collapse text-body" aria-label={t("canary.compare")}>
            <thead>
              <tr className="text-micro text-muted-foreground">
                <th className="h-7 text-start font-medium">{t("canary.metric")}</th>
                <th className="h-7 text-end font-medium">
                  {t("canary.stable")}
                  <span className="block truncate font-mono font-normal">
                    {c.stable?.version_id ?? "—"}
                  </span>
                </th>
                <th className="h-7 text-end font-medium">
                  {t("canary.canary")}
                  <span className="block truncate font-mono font-normal">
                    {c.canary?.version_id ?? "—"}
                  </span>
                </th>
              </tr>
            </thead>
            <tbody>
              {metrics.map((m) => (
                <tr key={m.label} className="border-t">
                  <th scope="row" className="h-8 text-start font-normal text-muted-foreground">
                    {m.label}
                  </th>
                  <td className="h-8 text-end tabular-nums">{m.value(c.stable)}</td>
                  <td
                    className={cn(
                      "h-8 text-end tabular-nums",
                      m.bad && "font-medium text-destructive-foreground",
                    )}
                  >
                    {m.value(c.canary)}
                    {m.bad && <span className="sr-only"> {t("canary.worse")}</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
        {c?.policy && (
          <Disclosure
            triggerClassName="min-h-6 w-fit gap-1 rounded-sm text-meta text-muted-foreground hover:text-foreground [&>svg]:size-3"
            title={t("canary.policy")}
          >
            <Json value={c.policy} />
          </Disclosure>
        )}
      </div>
      {deploy && (
        <div className="mt-auto flex flex-wrap items-end gap-2 border-t px-4 py-3">
          <form className="flex items-end gap-2" onSubmit={step}>
            <Field>
              <FieldLabel>{t("canary.set_share")}</FieldLabel>
              <Input
                size="sm"
                type="number"
                min={0.01}
                max={99.99}
                step={0.01}
                value={percent}
                onChange={(e) => setPercent(e.target.value)}
                required
                placeholder={String(Math.min(99, share * 2))}
                className="w-24"
              />
            </Field>
            <Button type="submit" size="sm" variant="outline" disabled={busy}>
              {t("canary.apply")}
            </Button>
          </form>
          <div className="ms-auto flex flex-wrap gap-2">
            <Button
              size="sm"
              variant="destructive-outline"
              disabled={busy}
              onClick={() => setConfirm("rollback")}
            >
              {t("canary.rollback")}
            </Button>
            <Button size="sm" disabled={busy} onClick={() => setConfirm("promote")}>
              {t("canary.promote")}
            </Button>
          </div>
        </div>
      )}
      <ConfirmDialog
        open={confirm !== null}
        onOpenChange={(o) => !o && setConfirm(null)}
        title={
          confirm === "rollback"
            ? t("canary.confirm_rollback", { env: env.name })
            : confirm === "share"
              ? t("canary.confirm_share", { env: env.name, percent: percent || "0" })
              : t("canary.confirm_promote", { env: env.name })
        }
        body={t(
          confirm === "rollback" ? "canary.confirm_rollback_body" : "canary.confirm_promote_body",
          { version: c?.canary?.version_id ?? "" },
        )}
        confirm={
          confirm === "rollback"
            ? t("canary.rollback")
            : confirm === "share"
              ? t("canary.apply")
              : t("canary.promote")
        }
        production={production}
        pending={busy}
        onConfirm={run}
      />
    </Panel>
  );
}
