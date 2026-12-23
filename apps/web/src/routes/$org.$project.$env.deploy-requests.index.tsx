// /deploy-requests (08 §2.5, 03 §21.4): deploys waiting for this env's approval gate (pushes, dashboard deploys,
// remotes, branch routing), and the decided ones.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { DataGrid } from "@/components/data-grid";
import { RepoTitle, repoTabs } from "@/components/git/shared";
import { MemberAvatar } from "@/components/member-avatar";
import { EnvLink, Page, PageHeader, StatusBadge, useBase, When } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";

export const Route = createFileRoute("/$org/$project/$env/deploy-requests/")({
  component: DeployRequests,
});

const STATUSES = ["pending", "applied", "rejected", "superseded", "failed"] as const;

function DeployRequests() {
  const { org, project, env } = Route.useRouteContext();
  const [status, setStatus] = useState("pending");
  const q = useOpPages<Out<"deploy_requests.list">>(
    "deploy_requests.list",
    {
      project_id: project.id,
      env_id: env.id,
      limit: 100,
      ...(status !== "all" ? { status } : {}),
    },
    { refetchOnWindowFocus: true },
  );
  const base = useBase();
  const navigate = useNavigate();
  return (
    <Page>
      <PageHeader title={<RepoTitle />} tabs={repoTabs(base)} />
      <DataGrid
        id="deploy-requests"
        label={t("requests.title")}
        // a failed query shows its error in the empty row, under the still usable status filter
        rows={
          q.isError
            ? []
            : q.data
              ? (q.data.pages.flatMap((p) => p.deploy_requests ?? []) ?? [])
              : undefined
        }
        paging={q}
        rowKey={(r) => r.id ?? r.commit ?? ""}
        loading={q.isPending}
        onOpen={(r) => void navigate({ href: `${base}/deploy-requests/${r.id}` })}
        rowActions={(r) => [
          !!r.commit && copyAction("copy-commit", t("menu.copy_commit"), r.commit),
        ]}
        toolbar={
          <Choice
            label={t("requests.status")}
            value={status}
            onChange={setStatus}
            options={[
              ...STATUSES.map((s) => ({ value: s, label: s })),
              { value: "all", label: t("invocations.all") },
            ]}
          />
        }
        empty={
          q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : (
            <EmptyState
              variant={status === "all" ? "first-run" : "no-results"}
              title={t("requests.empty")}
            />
          )
        }
        columns={[
          {
            id: "request",
            header: t("requests.request"),
            title: (r) => r.message || undefined,
            cell: (r) => (
              <EnvLink to={`/deploy-requests/${r.id}`}>
                {r.message || `${t("requests.commit")} ${shortSha(r.commit)}`}
              </EnvLink>
            ),
          },
          {
            id: "status",
            header: t("requests.status"),
            cell: (r) => <StatusBadge status={r.status} />,
          },
          {
            id: "source",
            header: t("requests.source"),
            cell: (r) => (r.source === "forge_pr" ? t("pr.title") : r.source),
          },
          {
            id: "branch",
            header: t("requests.branch"),
            cell: (r) => <span className="font-mono text-mono">{r.branch}</span>,
          },
          {
            id: "scripts",
            header: t("requests.scripts"),
            title: (r) => (r.changes ?? []).map((c) => c.slug ?? c.script).join(", "),
            cell: (r) => (r.changes ?? []).map((c) => c.slug ?? c.script).join(", "),
          },
          {
            id: "by",
            header: t("requests.by"),
            cell: (r) => (
              <span className="flex items-center gap-2">
                <MemberAvatar org={org} id={r.created_by} />
                {r.created_by}
              </span>
            ),
          },
          {
            id: "created",
            header: t("requests.created"),
            cell: (r) => <When at={r.created_at} />,
          },
        ]}
      />
    </Page>
  );
}
