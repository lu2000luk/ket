// /deploy-requests/$requestId (08 §2.5, 03 §21.4): one deploy request: commit, per-script changes with their
// diff against the live version, the capability diff (approving needs scripts:grant), approve or reject by a
// second member (the requester may withdraw their own).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { PullRequest, useRequestPull } from "@/components/forges/pull-request";
import { MemberAvatar } from "@/components/member-avatar";
import { capDiff, Page, PageHeader, StatusBadge, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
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
import { t } from "@/lib/i18n";
import { bpToPercent, type DeployRequest, type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/deploy-requests/$requestId")({
  component: RequestPage,
});

function RequestPage() {
  const { org, project, me } = Route.useRouteContext();
  const { requestId } = Route.useParams();
  const qc = useQueryClient();
  const { pull, isPending: pullPending } = useRequestPull(requestId);
  const q = useOpQuery<DeployRequest>("deploy_requests.get", {
    project_id: project.id,
    id: requestId,
  });
  const [reason, setReason] = useState("");
  const [open, setOpen] = useState<string | null>(null);
  const decided = (msg: string) => ({
    onSuccess: async () => {
      await invalidateOp(qc, "deploy_requests.get");
      await invalidateOp(qc, "script_deployments.list");
      toast.success(msg);
    },
    onError: (e: unknown) => toast.error(e),
  });
  // a pull request deploys when it is merged
  const later = pull?.state === "open";
  const approve = useOpMutation(
    "deploy_requests.approve",
    decided(t(later ? "pr.approved" : "requests.approved")),
  );
  const reject = useOpMutation("deploy_requests.reject", decided(t("requests.rejected")));

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  // the pull request too, so that nothing moves down when it arrives
  if (!q.data || pullPending) return <Skeleton className="m-6 h-40" />;
  const r = q.data;
  const env = project.environments.find((e) => e.id === r.env_id);
  const mine = r.created_by === me.member.id;
  const caps = Object.entries(r.cap_diff ?? {});
  const pending = r.status === "pending";

  return (
    <Page>
      <PageHeader
        title={r.message || t("requests.commit_title", { sha: shortSha(r.commit) })}
        description={t("requests.to_env", {
          env: env?.name ?? r.env_id ?? "",
          branch: r.branch ?? "",
        })}
        actions={<StatusBadge status={r.status} />}
      />
      <dl className="grid grid-cols-4 gap-3 text-sm">
        <div className="rounded-md border p-3">
          <dt className="text-muted-foreground text-xs">{t("requests.commit")}</dt>
          <dd>
            <code>{shortSha(r.commit)}</code>
          </dd>
        </div>
        <div className="rounded-md border p-3">
          <dt className="text-muted-foreground text-xs">{t("requests.source")}</dt>
          <dd>{r.source === "forge_pr" ? t("pr.title") : r.source}</dd>
        </div>
        <div className="rounded-md border p-3">
          <dt className="text-muted-foreground text-xs">{t("requests.by")}</dt>
          <dd className="flex min-w-0 items-center gap-2">
            <MemberAvatar org={org} id={r.created_by} />
            <span className="truncate">{r.created_by}</span>
          </dd>
        </div>
        <div className="rounded-md border p-3">
          <dt className="text-muted-foreground text-xs">{t("requests.created")}</dt>
          <dd>
            <When at={r.created_at} />
          </dd>
        </div>
      </dl>
      {r.reason && (
        <Alert>
          <AlertDescription>{r.reason}</AlertDescription>
        </Alert>
      )}
      {pull && <PullRequest pr={pull} />}
      {caps.length > 0 && (
        <Alert variant="warning">
          <AlertTitle>{t("requests.caps_title")}</AlertTitle>
          <AlertDescription>
            <ul>
              {caps.map(([slug, list]) => (
                <li key={slug}>
                  <code>{slug}</code>: {capDiff(list)}
                </li>
              ))}
            </ul>
          </AlertDescription>
        </Alert>
      )}
      <Card>
        <CardHeader>
          <CardTitle>{t("requests.changes")}</CardTitle>
        </CardHeader>
        <CardPanel className="flex flex-col gap-4">
          <Table aria-label={t("requests.changes")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("requests.script")}</TableHead>
                <TableHead>{t("requests.op")}</TableHead>
                <TableHead>{t("deployments.track")}</TableHead>
                <TableHead>{t("requests.from_to")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("versions.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(r.changes ?? []).map((c) => (
                <TableRow key={`${c.script}-${c.track}`}>
                  <TableCell className="font-mono text-xs">{c.slug ?? c.script}</TableCell>
                  <TableCell>{c.op}</TableCell>
                  <TableCell>
                    {c.track}
                    {c.track === "canary" && ` ${bpToPercent(c.rollout_bp)} %`}
                  </TableCell>
                  <TableCell className="font-mono text-xs">
                    {c.base ?? "∅"} → {c.op === "end" ? "∅" : c.version}
                  </TableCell>
                  <TableCell>
                    {c.base && c.version && c.op === "deploy" && (
                      <Button
                        size="xs"
                        variant="outline"
                        aria-expanded={open === c.version}
                        onClick={() => setOpen(open === c.version ? null : (c.version ?? null))}
                      >
                        {t("requests.show_diff")}
                      </Button>
                    )}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
          {open &&
            (() => {
              const c = r.changes?.find((x) => x.version === open);
              return c?.base ? <ChangeDiff from={c.base} to={open} /> : null;
            })()}
        </CardPanel>
      </Card>
      {pending && can(project, "scripts:deploy") && (
        <Card>
          <CardHeader>
            <CardTitle>{t("requests.decide")}</CardTitle>
          </CardHeader>
          <CardPanel className="flex items-end gap-3">
            <Field className="w-96">
              <FieldLabel>{t("requests.reason")}</FieldLabel>
              <Input value={reason} onChange={(e) => setReason(e.target.value)} maxLength={500} />
            </Field>
            {!mine && (
              <Button
                loading={approve.isPending}
                onClick={() =>
                  approve.mutate({ env_id: r.env_id, id: r.id, ...(reason ? { reason } : {}) })
                }
              >
                {t(later ? "pr.approve" : "requests.approve")}
              </Button>
            )}
            <Button
              variant="destructive-outline"
              loading={reject.isPending}
              onClick={() =>
                reject.mutate({ env_id: r.env_id, id: r.id, ...(reason ? { reason } : {}) })
              }
            >
              {mine ? t("requests.withdraw") : t("requests.reject")}
            </Button>
            {mine && <p className="text-muted-foreground text-sm">{t("requests.second_member")}</p>}
          </CardPanel>
        </Card>
      )}
      {r.decided_by && (
        <p className="text-muted-foreground text-sm">
          {t("requests.decided_by", { who: r.decided_by })} · <When at={r.updated_at} />
        </p>
      )}
    </Page>
  );
}

function ChangeDiff({ from, to }: { from: string; to: string }) {
  const { project } = Route.useRouteContext();
  const d = useOpQuery<Out<"script_versions.diff">>("script_versions.diff", {
    project_id: project.id,
    from,
    to,
  });
  if (d.isError) return <QueryError error={d.error} />;
  if (!d.data) return <Skeleton className="h-24" />;
  return (
    <section className="flex flex-col gap-3" aria-label={t("requests.diff")}>
      {(d.data.capabilities?.escalation ?? []).length > 0 && (
        <p className="text-warning-foreground text-sm">
          {t("versions.escalation")}: {capDiff(d.data.capabilities?.escalation)}
        </p>
      )}
      {(d.data.files ?? []).map((f) => (
        <section key={f.path} aria-label={f.path}>
          <h3 className="mb-1 flex items-center gap-2 font-mono text-sm">
            {f.path} <StatusBadge status={f.status} />
          </h3>
          <pre className="max-h-96 overflow-auto rounded-md border bg-muted p-2 font-mono text-xs">
            {f.patch}
          </pre>
        </section>
      ))}
    </section>
  );
}
