// `/cohorts` (08 §2.5, 02 §10.6): the project's cohorts (cohorts.list): new dynamic cohort from rules, new static
// cohort from a CSV of ids (cohorts.import_csv), duplicate and delete.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Plus, Trash2, Upload } from "lucide-react";
import { useState } from "react";
import { CsvImportDialog } from "@/components/data/csv-import";
import { Confirm, LoadMore, PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { SaveCohortDialog } from "@/components/data/save-cohort";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpMutation } from "@/lib/api";
import { type Cohort, type Rule, useOpPages } from "@/lib/data";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/cohorts/")({ component: Cohorts });

function Cohorts() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const write = can(project, "cohorts:write");
  const [creating, setCreating] = useState(false);
  const [rules, setRules] = useState<Rule[]>([]);
  const [saving, setSaving] = useState(false);
  const [importing, setImporting] = useState(false);
  const [deleting, setDeleting] = useState<Cohort | null>(null);
  const q = useOpPages<{ cohorts: Cohort[]; next?: string | null }>(
    "cohorts.list",
    { project_id: project.id, limit: 100 },
    { enabled: can(project, "cohorts:read") },
  );
  const duplicate = useOpMutation<Cohort>("cohorts.duplicate", {
    onSuccess: (c) => {
      toast.success(t("cohorts.created", { name: c.name }));
      void navigate({ href: `${base}/cohorts/${encodeURIComponent(c.id)}` });
    },
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("cohorts.delete", {
    onSuccess: () => {
      toast.success(t("cohorts.deleted"));
      setDeleting(null);
    },
    onError: (e) => toast.error(e),
  });
  if (!can(project, "cohorts:read")) return <NoAccess />;
  const cohorts = q.data?.pages.flatMap((p) => p.cohorts) ?? [];
  const filled = completeRules(rules);

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={t("cohorts.title")}
        description={t("cohorts.body")}
        actions={
          write && (
            <>
              <Button variant="outline" onClick={() => setImporting(true)}>
                <Upload aria-hidden />
                {t("cohorts.import_csv")}
              </Button>
              <Button onClick={() => setCreating(!creating)} aria-expanded={creating}>
                <Plus aria-hidden />
                {t("cohorts.new")}
              </Button>
            </>
          )
        }
      />
      {creating && (
        <Card>
          <CardHeader>
            <CardTitle>{t("cohorts.new")}</CardTitle>
            <CardDescription>{t("cohorts.new_body")}</CardDescription>
          </CardHeader>
          <CardPanel className="flex flex-col gap-4">
            <RulesEditor
              label={t("cohorts.rules")}
              rules={rules}
              onChange={setRules}
              scopes={["user", "behavior", "cohort"]}
              cohorts={cohorts.map((c) => ({ value: c.id, label: c.name }))}
            />
            <div>
              <Button disabled={filled.length === 0} onClick={() => setSaving(true)}>
                {t("cohorts.create")}
              </Button>
            </div>
          </CardPanel>
        </Card>
      )}
      {q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : cohorts.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("cohorts.empty")}</p>
      ) : (
        <Table aria-label={t("cohorts.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("cohorts.name")}</TableHead>
              <TableHead>{t("cohorts.kind")}</TableHead>
              <TableHead>{t("cohorts.description")}</TableHead>
              <TableHead>{t("cohorts.updated")}</TableHead>
              {write && (
                <TableHead>
                  <span className="sr-only">{t("data.actions")}</span>
                </TableHead>
              )}
            </TableRow>
          </TableHeader>
          <TableBody>
            {cohorts.map((c) => (
              <TableRow key={c.id}>
                <TableCell>
                  <Link
                    to={`${base}/cohorts/${encodeURIComponent(c.id)}` as "/"}
                    className="font-medium"
                  >
                    {c.name}
                  </Link>
                </TableCell>
                <TableCell>
                  <Badge variant="outline">{t(`cohorts.kind_${c.kind}` as MessageKey)}</Badge>
                </TableCell>
                <TableCell className="max-w-80 truncate" title={c.description ?? undefined}>
                  {c.description ?? "—"}
                </TableCell>
                <TableCell>{c.updated_at ? formatDateTime(c.updated_at) : "—"}</TableCell>
                {write && (
                  <TableCell className="text-end">
                    <Button
                      size="icon-sm"
                      variant="ghost"
                      aria-label={t("cohorts.duplicate_label", { name: c.name })}
                      onClick={() => duplicate.mutate({ project_id: project.id, id: c.id })}
                    >
                      <Copy aria-hidden />
                    </Button>
                    <Button
                      size="icon-sm"
                      variant="ghost"
                      aria-label={t("cohorts.delete_label", { name: c.name })}
                      onClick={() => setDeleting(c)}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  </TableCell>
                )}
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      <LoadMore q={q} />
      <SaveCohortDialog
        open={saving}
        onOpenChange={setSaving}
        source={{ kind: "rules", rules: filled }}
        projectId={project.id}
        envId={env.id}
        base={base}
      />
      <CsvImportDialog
        open={importing}
        onOpenChange={setImporting}
        projectId={project.id}
        base={base}
      />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("cohorts.delete_title", { name: deleting?.name ?? "" })}
        description={t("cohorts.delete_body")}
        action={t("cohorts.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, id: deleting.id })}
      />
    </div>
  );
}
