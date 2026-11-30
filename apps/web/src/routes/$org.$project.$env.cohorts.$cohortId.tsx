// `/cohorts/$cohortId` (08 §2.5, 02 §10.6): one cohort as an entity page. The header holds the name, kind and this
// env's size, "Refresh now" (cohorts.materialize) and a menu (duplicate, CSV import of a static cohort, delete). The
// main column has the definition form (name, description; match all/any and user, behavior and nested cohort rules
// of a dynamic cohort, the id count of a static one), the size history chart (cohorts.size_history) and the members
// (cohorts.members); the sidebar holds the facts and the CSV export with chosen properties (cohorts.export, every
// page).
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Download, Ellipsis, RefreshCw, Trash2, Upload } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { TimeSeries } from "@/components/charts/time-series";
import { CsvImportDialog } from "@/components/data/csv-import";
import { Choice, Confirm, LoadMore } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { DetailLayout, Facts, Page, PageHeader, Section, SidePanel } from "@/components/page";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import {
  ChartSkeleton,
  EmptyState,
  ListSkeleton,
  NoAccess,
  PageSkeleton,
  QueryError,
} from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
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
  if (q.isPending) return <PageSkeleton />;
  const c = q.data;
  const mat = c.materializations?.find((m) => m.env_id === env.id);
  const def = c.definition as { ids?: unknown[]; id_count?: number; id_type?: string };

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("cohorts.title"), href: `${base}/cohorts` }, { label: c.name }]}
        title={c.name}
        description={c.description || undefined}
        meta={
          <>
            <StatusBadge
              tone={c.kind === "dynamic" ? "info" : "neutral"}
              label={t(`cohorts.kind_${c.kind}` as MessageKey)}
            />
            <span className="tabular-nums">
              {mat?.size != null
                ? t("cohort.size", {
                    n: formatNumber(mat.size),
                    at: mat.materialized_at ? formatDateTime(mat.materialized_at) : "—",
                  })
                : t("cohort.not_materialized")}
            </span>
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
            {write && (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      size="icon"
                      variant="ghost"
                      aria-label={t("cohort.more")}
                      title={t("cohort.more")}
                    />
                  }
                >
                  <Ellipsis aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem
                    disabled={duplicate.isPending}
                    onClick={() => duplicate.mutate({ project_id: project.id, id: c.id })}
                  >
                    <Copy aria-hidden />
                    {t("cohort.duplicate")}
                  </MenuItem>
                  {c.kind === "static" && (
                    <MenuItem onClick={() => setImporting(true)}>
                      <Upload aria-hidden />
                      {t("cohorts.import_csv")}
                    </MenuItem>
                  )}
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => setDeleting(true)}>
                    <Trash2 aria-hidden />
                    {t("cohorts.delete")}
                  </MenuItem>
                </MenuPopup>
              </Menu>
            )}
          </>
        }
      />
      <AgentChangeLine type="cohorts" id={c.id} />
      {mat?.last_error && (
        <Alert variant="error">
          <AlertTitle>{t("cohort.refresh_failed")}</AlertTitle>
          <AlertDescription>{t("cohort.last_error", { error: mat.last_error })}</AlertDescription>
        </Alert>
      )}
      <DetailLayout
        aside={
          <>
            <SidePanel title={t("cohort.facts")}>
              <Facts
                items={[
                  [t("cohorts.kind"), t(`cohorts.kind_${c.kind}` as MessageKey)],
                  [
                    t("cohort.members"),
                    mat?.size != null ? (
                      <span key="n" className="tabular-nums">
                        {formatNumber(mat.size)}
                      </span>
                    ) : null,
                  ],
                  [
                    t("cohort.refreshed"),
                    mat?.materialized_at && <Ago iso={mat.materialized_at} />,
                  ],
                  [t("cohort.version"), mat?.version != null ? `v${mat.version}` : null],
                  ...(c.kind === "static"
                    ? ([
                        [t("cohort.id_type"), def.id_type ?? "app_user_id"],
                        [t("cohort.ids"), formatNumber((def.ids?.length ?? def.id_count) || 0)],
                      ] as [string, string][])
                    : []),
                  [t("cohorts.updated"), c.updated_at && <Ago iso={c.updated_at} />],
                  [
                    t("cohort.id"),
                    <span key="id" className="font-mono text-mono">
                      {c.id}
                    </span>,
                  ],
                ]}
              />
            </SidePanel>
            <ExportPanel ctx={ctx} cohort={c} />
          </>
        }
      >
        <Editor key={c.updated_at ?? c.id} ctx={ctx} cohort={c} write={write} />
        <SizeHistory envId={env.id} id={c.id} />
        <Members ctx={ctx} cohort={c} />
      </DetailLayout>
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
    </Page>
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
    <Section
      title={t("cohort.definition")}
      description={
        cohort.kind === "dynamic"
          ? t("cohort.dynamic_body")
          : t("cohort.static_body", {
              n: formatNumber(
                (def.ids?.length ?? (cohort.definition as { id_count?: number }).id_count) || 0,
              ),
              type: def.id_type ?? "app_user_id",
            })
      }
    >
      <form className="flex flex-col gap-4 rounded-xl border bg-card p-4" onSubmit={submit}>
        <fieldset disabled={!write} className="flex flex-col gap-4">
          <div className="grid gap-4 md:grid-cols-2">
            <Field>
              <FieldLabel>{t("cohorts.name")}</FieldLabel>
              <Input name="name" required maxLength={200} defaultValue={cohort.name} />
            </Field>
            <OptionalFields>
              <OptionalField label={t("cohorts.description")} set={!!cohort.description}>
                <Field>
                  <FieldLabel>{t("cohorts.description")}</FieldLabel>
                  <Textarea name="description" rows={1} defaultValue={cohort.description ?? ""} />
                </Field>
              </OptionalField>
            </OptionalFields>
          </div>
          {cohort.kind === "dynamic" && (
            <div className="flex flex-col gap-2 border-t pt-4">
              <div className="flex items-center gap-2 text-body">
                <span>{t("cohort.match_prefix")}</span>
                <Choice
                  size="sm"
                  label={t("cohort.match")}
                  value={match}
                  onChange={setMatch}
                  options={[
                    { value: "all", label: t("cohort.match_all") },
                    { value: "any", label: t("cohort.match_any") },
                  ]}
                />
              </div>
              <RulesEditor
                label={t("cohorts.rules")}
                rules={rules}
                onChange={setRules}
                scopes={["user", "behavior", "cohort"]}
                cohorts={(others.data?.cohorts ?? [])
                  .filter((o) => o.id !== cohort.id)
                  .map((o) => ({ value: o.id, label: o.name }))}
              />
            </div>
          )}
        </fieldset>
        {error && (
          <p role="alert" className="text-body text-destructive-foreground">
            {error}
          </p>
        )}
        {write && (
          <div className="flex justify-end border-t pt-4">
            <Button type="submit" size="sm" loading={save.isPending}>
              {t("common.save")}
            </Button>
          </div>
        )}
      </form>
    </Section>
  );
}

function SizeHistory({ envId, id }: { envId: string; id: string }) {
  const q = useOpQuery<{ points: { materialized_at: string; size: number; version: number }[] }>(
    "cohorts.size_history",
    { env_id: envId, id, limit: 100 },
    { staleTime: 0 },
  );
  const pts = [...(q.data?.points ?? [])].reverse();
  const rows = pts.map((p) => [formatDateTime(p.materialized_at), p.size]);
  return (
    <Section title={t("cohort.history")} description={t("cohort.history_body")}>
      <div className="rounded-xl border bg-card p-4">
        {q.isPending ? (
          <ChartSkeleton height={180} />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : pts.length === 0 ? (
          <EmptyState title={t("cohort.not_materialized")} description={t("cohort.history_none")} />
        ) : (
          <ChartFrame
            label={t("cohort.history")}
            summary={t("cohort.history_summary", {
              n: formatNumber(pts[pts.length - 1].size),
              runs: formatNumber(pts.length),
            })}
            csv={() => ({ columns: [t("cohort.refreshed"), t("cohort.members")], rows })}
            table={() => (
              <DataTable
                caption={t("cohort.history")}
                columns={[t("cohort.refreshed"), t("cohort.members")]}
                rows={rows}
              />
            )}
          >
            {(describedBy) => (
              <TimeSeries
                cols={{
                  xs: pts.map((p) => Date.parse(p.materialized_at) / 1000),
                  ys: [pts.map((p) => p.size)],
                  labels: [t("cohort.members")],
                }}
                mode="area"
                height={180}
                label={t("cohort.history")}
                describedBy={describedBy}
                interval="hour"
              />
            )}
          </ChartFrame>
        )}
      </div>
    </Section>
  );
}

function Members({ ctx, cohort }: { ctx: Ctx; cohort: Cohort }) {
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  const q = useOpPages<{ members: string[]; next?: string | null }>("cohorts.members", {
    env_id: ctx.env.id,
    id: cohort.id,
    limit: 100,
  });
  const members = q.data?.pages.flatMap((p) => p.members) ?? [];
  return (
    <Section title={t("cohort.members")}>
      {q.isPending ? (
        <ListSkeleton rows={4} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : members.length === 0 ? (
        <EmptyState title={t("cohort.no_members")} description={t("cohort.no_members_body")} />
      ) : (
        <ul
          aria-label={t("cohort.members")}
          className="grid gap-px overflow-hidden rounded-xl border bg-border sm:grid-cols-2 xl:grid-cols-3"
        >
          {members.map((id) => (
            <li key={id} className="min-w-0 bg-card">
              <Link
                to={`${base}/users/${encodeURIComponent(id)}` as "/"}
                className="block truncate px-3 py-2 font-mono text-mono outline-none hover:bg-muted focus-visible:bg-muted"
              >
                {id}
              </Link>
            </li>
          ))}
        </ul>
      )}
      <LoadMore q={q} />
    </Section>
  );
}

function ExportPanel({ ctx, cohort }: { ctx: Ctx; cohort: Cohort }) {
  const api = useApi();
  const [keys, setKeys] = useState("email, name");
  const [exporting, setExporting] = useState(false);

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
    <SidePanel title={t("cohort.export_title")}>
      <div className="flex flex-col gap-3">
        <Field>
          <FieldLabel>{t("cohort.export_props")}</FieldLabel>
          <Input
            size="sm"
            className="font-mono"
            value={keys}
            onChange={(e) => setKeys(e.target.value)}
          />
          <FieldDescription>{t("cohort.export_props_help")}</FieldDescription>
        </Field>
        <div>
          <Button size="sm" variant="outline" loading={exporting} onClick={() => void exportCsv()}>
            <Download aria-hidden />
            {t("cohort.export")}
          </Button>
        </div>
      </div>
    </SidePanel>
  );
}
