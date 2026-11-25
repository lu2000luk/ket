// /deploy-requests (08 §2.5, 03 §21.4): deploys waiting for this env's approval gate (pushes, dashboard deploys,
// remotes, branch routing), and the decided ones.
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  ChoiceField,
  EnvLink,
  Page,
  PageHeader,
  StatusBadge,
  When,
} from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { PersonAvatar } from "@/components/ui/avatar";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";

export const Route = createFileRoute("/$org/$project/$env/deploy-requests/")({
  component: DeployRequests,
});

const STATUSES = ["pending", "applied", "rejected", "superseded", "failed"] as const;

function DeployRequests() {
  const { project, env } = Route.useRouteContext();
  const [status, setStatus] = useState("pending");
  const q = useOpQuery<Out<"deploy_requests.list">>(
    "deploy_requests.list",
    {
      project_id: project.id,
      env_id: env.id,
      limit: 100,
      ...(status !== "all" ? { status } : {}),
    },
    { refetchOnWindowFocus: true },
  );
  return (
    <Page>
      <PageHeader
        title={t("requests.title")}
        description={t("requests.description", { env: env.name })}
      />
      <ChoiceField
        className="w-48"
        label={t("requests.status")}
        value={status}
        onChange={setStatus}
        choices={[
          ...STATUSES.map((s) => ({ value: s, label: s })),
          { value: "all", label: t("invocations.all") },
        ]}
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : (q.data.deploy_requests ?? []).length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("requests.empty")}</p>
      ) : (
        <Table aria-label={t("requests.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("requests.request")}</TableHead>
              <TableHead>{t("requests.status")}</TableHead>
              <TableHead>{t("requests.source")}</TableHead>
              <TableHead>{t("requests.branch")}</TableHead>
              <TableHead>{t("requests.scripts")}</TableHead>
              <TableHead>{t("requests.by")}</TableHead>
              <TableHead>{t("requests.created")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(q.data.deploy_requests ?? []).map((r) => (
              <TableRow key={r.id}>
                <TableCell>
                  <EnvLink to={`/deploy-requests/${r.id}`}>
                    {r.message || `${t("requests.commit")} ${shortSha(r.commit)}`}
                  </EnvLink>
                </TableCell>
                <TableCell>
                  <StatusBadge status={r.status} />
                </TableCell>
                <TableCell>{r.source}</TableCell>
                <TableCell className="font-mono text-xs">{r.branch}</TableCell>
                <TableCell className="text-xs">
                  {(r.changes ?? []).map((c) => c.slug ?? c.script).join(", ")}
                </TableCell>
                <TableCell className="text-xs">
                  <span className="flex items-center gap-1.5">
                    {r.created_by && <PersonAvatar id={r.created_by} size={16} />}
                    {r.created_by}
                  </span>
                </TableCell>
                <TableCell>
                  <When at={r.created_at} />
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
    </Page>
  );
}
