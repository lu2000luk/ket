// `/cohorts/$cohortId` (08 §2.5, 02 §10.6): one cohort. Name and description; the rules editor of a dynamic cohort
// (match all/any; user property, behavior and nested cohort rules) or the id list of a static one (CSV replace or
// append); refresh now (cohorts.materialize), size history (cohorts.size_history), members (cohorts.members) and a
// CSV export with chosen properties (cohorts.export, every page), duplicate and delete.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Download, RefreshCw, Trash2, Upload } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { CsvImportDialog } from "@/components/data/csv-import";
import { Choice, Confirm, LoadMore, PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { TimeChart } from "@/components/data/time-chart";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type Cohort, downloadText, joinCsvPages, type Rule, useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/cohorts/$cohortId")({
  component: CohortPage,
});

type Ctx = ReturnType<typeof Route.useRouteContext>;

function CohortPage() {
  const ctx = Route.useRouteContext();
  const { project, env } = ctx;
  const { cohortId } = Route.useParams();
  const base = `/${ctx.org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const write = can(project, "cohorts:write");
  const [deleting, setDeleting] = useState(false);
  const [importing, setImporting] = useState(false);
  const q = useOpQuery<Cohort>(
    "cohorts.get",
    { project_id: project.id, id: cohortId },
    { enabled: can(project, "cohorts:read") },
  );
  const refresh = useOpMutation("cohorts.materialize", {
    onSuccess: () => toast.success(t("cohort.refresh_queued")),
    onError: (e) => toast.error(e),
  });
  const duplicate = useOpMutation<Cohort>("cohorts.duplicate", {
    onSuccess: (c) => void navigate({ href: `${base}/cohorts/${encodeURIComponent(c.id)}` }),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("cohorts.delete", {
    onSuccess: () => {
      toast.success(t("cohorts.deleted"));
      void navigate({ href: `${base}/cohorts` });
    },
    onError: (e) => toast.error(e),
  });
  if (!can(project, "cohorts:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="m-6 h-64" />;
  const c = q.data;
  const mat = c.materializations?.find((m) => m.env_id === env.id);

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={c.name}
        description={
          <>
            <Badge variant="outline" className="me-2">
              {t(`cohorts.kind_${c.kind}` as MessageKey)}
            </Badge>
            {mat?.size != null
              ? t("cohort.size", {
                  n: formatNumber(mat.size),
                  at: mat.materialized_at ? formatDateTime(mat.materialized_at) : "—",
                })
              : t("cohort.not_materialized")}
          </>
        }
        actions={
          <>
            <OpenInScratchpad kind="cohort" id={c.id} />
            {write && (
              <Button
                variant="outline"
                loading={refresh.isPending}
                onClick={() => refresh.mutate({ env_id: env.id, id: c.id })}
              >
                <RefreshCw aria-hidden />
                {t("cohort.refresh")}
              </Button>
            )}
            {write && c.kind === "static" && (
              <Button variant="outline" onClick={() => setImporting(true)}>
                <Upload aria-hidden />
                {t("cohorts.import_csv")}
              </Button>
            )}
            {write && (
              <Button
                variant="outline"
                loading={duplicate.isPending}
                onClick={() => duplicate.mutate({ project_id: project.id, id: c.id })}
              >
                <Copy aria-hidden />
                {t("cohort.duplicate")}
              </Button>
            )}
            {write && (
              <Button variant="destructive-outline" onClick={() => setDeleting(true)}>
                <Trash2 aria-hidden />
                {t("cohorts.delete")}
              </Button>
            )}
          </>
        }
      />
      <AgentChangeLine type="cohorts" id={c.id} />
      {mat?.last_error && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {t("cohort.last_error", { error: mat.last_error })}
        </p>
      )}
      <div className="grid gap-6 lg:grid-cols-2">
        <Editor key={c.updated_at ?? c.id} ctx={ctx} cohort={c} write={write} />
        <SizeHistory envId={env.id} id={c.id} />
      </div>
      <Members ctx={ctx} cohort={c} />
      <CsvImportDialog
        open={importing}
        onOpenChange={setImporting}
        projectId={project.id}
        base={base}
        cohort={c}
      />
      <Confirm
        open={deleting}
        onOpenChange={setDeleting}
        title={t("cohorts.delete_title", { name: c.name })}
        description={t("cohorts.delete_body")}
        action={t("cohorts.delete")}
        loading={del.isPending}
        onConfirm={() => del.mutate({ project_id: project.id, id: c.id })}
      />
    </div>
  );
}

function Editor({ ctx, cohort, write }: { ctx: Ctx; cohort: Cohort; write: boolean }) {
  const def = cohort.definition as {
    match?: "all" | "any";
    rules?: Rule[];
    id_type?: string;
    ids?: unknown[];
  };
  const [rules, setRules] = useState<Rule[]>(def.rules ?? []);
  const [match, setMatch] = useState<string>(def.match ?? "all");
  const [error, setError] = useState<string | null>(null);
  const others = useOpQuery<{ cohorts: Cohort[] }>("cohorts.list", {
    project_id: ctx.project.id,
    limit: 200,
  });
  const save = useOpMutation("cohorts.update", {
    onSuccess: () => toast.success(t("cohort.saved")),
    onError: (e) => setError(errorMessage(e)),
  });

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    setError(null);
    save.mutate({
      project_id: ctx.project.id,
      id: cohort.id,
      name: String(f.get("name")),
      description: String(f.get("description") ?? ""),
      ...(cohort.kind === "dynamic" ? { definition: { match, rules: completeRules(rules) } } : {}),
    });
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("cohort.definition")}</CardTitle>
        <CardDescription>
          {cohort.kind === "dynamic"
            ? t("cohort.dynamic_body")
            : t("cohort.static_body", {
                n: formatNumber(
                  (def.ids?.length ?? (cohort.definition as { id_count?: number }).id_count) || 0,
                ),
                type: def.id_type ?? "app_user_id",
              })}
        </CardDescription>
      </CardHeader>
      <CardPanel>
        <form className="flex flex-col gap-4" onSubmit={submit}>
          <fieldset disabled={!write} className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("cohorts.name")}</FieldLabel>
              <Input name="name" required maxLength={200} defaultValue={cohort.name} />
            </Field>
            <OptionalFields>
              <OptionalField label={t("cohorts.description")} set={!!cohort.description}>
                <Field>
                  <FieldLabel>{t("cohorts.description")}</FieldLabel>
                  <Textarea name="description" rows={2} defaultValue={cohort.description ?? ""} />
                </Field>
              </OptionalField>
            </OptionalFields>
            {cohort.kind === "dynamic" && (
              <>
                <Choice
                  label={t("cohort.match")}
                  value={match}
                  onChange={setMatch}
                  options={[
                    { value: "all", label: t("cohort.match_all") },
                    { value: "any", label: t("cohort.match_any") },
                  ]}
                />
                <RulesEditor
                  label={t("cohorts.rules")}
                  rules={rules}
                  onChange={setRules}
                  scopes={["user", "behavior", "cohort"]}
                  cohorts={(others.data?.cohorts ?? [])
                    .filter((o) => o.id !== cohort.id)
                    .map((o) => ({ value: o.id, label: o.name }))}
                />
              </>
            )}
          </fieldset>
          {error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {error}
            </p>
          )}
          {write && (
            <div>
              <Button type="submit" loading={save.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
      </CardPanel>
    </Card>
  );
}

function SizeHistory({ envId, id }: { envId: string; id: string }) {
  const q = useOpQuery<{ points: { materialized_at: string; size: number; version: number }[] }>(
    "cohorts.size_history",
    { env_id: envId, id, limit: 100 },
    { staleTime: 0 },
  );
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("cohort.history")}</CardTitle>
      </CardHeader>
      <CardPanel>
        {q.isPending ? (
          <Skeleton className="h-40 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : q.data.points.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("cohort.not_materialized")}</p>
        ) : (
          <TimeChart
            label={t("cohort.history")}
            xLabel={t("cohort.refreshed")}
            yLabel={t("cohort.members")}
            format={(ms) => formatDateTime(new Date(ms).toISOString())}
            points={[...q.data.points]
              .reverse()
              .map((p) => ({ x: Date.parse(p.materialized_at), y: p.size }))}
          />
        )}
      </CardPanel>
    </Card>
  );
}

function Members({ ctx, cohort }: { ctx: Ctx; cohort: Cohort }) {
  const api = useApi();
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  const [keys, setKeys] = useState("email, name");
  const [exporting, setExporting] = useState(false);
  const q = useOpPages<{ members: string[]; next?: string | null }>("cohorts.members", {
    env_id: ctx.env.id,
    id: cohort.id,
    limit: 100,
  });
  const members = q.data?.pages.flatMap((p) => p.members) ?? [];

  async function exportCsv() {
    setExporting(true);
    try {
      const properties = keys
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);
      const parts: string[] = [];
      let after: string | null | undefined;
      do {
        const page = await api.op<{ csv: string; next?: string | null }>("cohorts.export", {
          env_id: ctx.env.id,
          id: cohort.id,
          format: "csv",
          limit: 5000,
          ...(properties.length ? { properties } : {}),
          ...(after ? { after } : {}),
        });
        parts.push(page.csv);
        after = page.next;
      } while (after);
      downloadText(
        `${cohort.name.replace(/[^\w.-]+/g, "_") || cohort.id}.csv`,
        joinCsvPages(parts),
      );
    } catch (e) {
      toast.error(e);
    } finally {
      setExporting(false);
    }
  }

  return (
    <Card>
      <CardHeader className="flex flex-row flex-wrap items-end justify-between gap-4">
        <div>
          <CardTitle>{t("cohort.members")}</CardTitle>
        </div>
        {can(ctx.project, "cohorts:read") && (
          <div className="flex flex-wrap items-end gap-2">
            <Field className="w-64">
              <FieldLabel>{t("cohort.export_props")}</FieldLabel>
              <Input value={keys} onChange={(e) => setKeys(e.target.value)} />
              <FieldDescription>{t("cohort.export_props_help")}</FieldDescription>
            </Field>
            <Button variant="outline" loading={exporting} onClick={() => void exportCsv()}>
              <Download aria-hidden />
              {t("cohort.export")}
            </Button>
          </div>
        )}
      </CardHeader>
      <CardPanel>
        {q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : members.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("cohort.no_members")}</p>
        ) : (
          <ul
            aria-label={t("cohort.members")}
            className="grid gap-1 font-mono text-sm sm:grid-cols-2 lg:grid-cols-3"
          >
            {members.map((id) => (
              <li key={id} className="truncate">
                <Link to={`${base}/users/${encodeURIComponent(id)}` as "/"}>{id}</Link>
              </li>
            ))}
          </ul>
        )}
        <LoadMore q={q} />
      </CardPanel>
    </Card>
  );
}
