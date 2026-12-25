// `/compliance/requests/forms` (14 §15): the environment's data request forms with what was sent in the last 30 days.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { FileText, Plus } from "lucide-react";
import { useState } from "react";
import { NameDialog } from "@/components/compliance/dsr-form/dialogs";
import { useFormActions } from "@/components/compliance/dsr-form/use-form-actions";
import { dsrTabs } from "@/components/compliance/dsr-tabs";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { HideWhenEmpty } from "@/components/page";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpPages } from "@/lib/data";
import { type DataRequestForm, undecided } from "@/lib/dsr";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/forms/")({
  head: () => ({ meta: [{ title: `${t("dsr.tab_forms")} · Ket` }] }),
  component: FormsPage,
});

type Row = NonNullable<Schemas["DsrFormsListOutput"]["forms"]>[number];

const sent = (f: Row) => Object.values(f.submissions ?? {}).reduce((a, b) => a + Number(b), 0);
const waiting = (f: Row) =>
  Object.entries(f.submissions ?? {}).reduce((a, [s, n]) => a + (undecided(s) ? Number(n) : 0), 0);

function FormsPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const canWrite = can(project, "compliance:write");
  const [find, setFind] = useState("");
  const [creating, setCreating] = useState(false);
  const { actions, dialogs } = useFormActions({ envId: env.id, canWrite });
  const q = useOpPages<Schemas["DsrFormsListOutput"]>(
    "dsr_forms.list",
    { env_id: env.id, q: find.trim() || undefined, limit: 50 },
    { enabled: can(project, "compliance:read") },
  );
  const open = (id: string | undefined) =>
    id &&
    void navigate({
      to: "/$org/$project/$env/compliance/requests/forms/$formId",
      params: { ...params, formId: id },
    });
  const create = useSave<DataRequestForm>("dsr_forms.create", (f) => open(f.id), null);
  if (!can(project, "compliance:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.forms ?? []);
  const newButton = canWrite && (
    <Button onClick={() => setCreating(true)}>
      <Plus aria-hidden />
      {t("dsrf.new")}
    </Button>
  );
  const columns: Column<Row>[] = [
    {
      id: "name",
      header: t("dsrf.name"),
      className: "min-w-52",
      cell: (f) => (
        <TwoLine
          primary={
            <Link
              to="/$org/$project/$env/compliance/requests/forms/$formId"
              params={{ ...params, formId: f.id ?? "" }}
              className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            >
              {f.name}
            </Link>
          }
          secondary={<span className="font-mono">{f.slug}</span>}
        />
      ),
    },
    {
      id: "status",
      header: t("dsri.status"),
      cell: (f) => (
        <span className="flex items-center gap-2">
          <StatusBadge status={f.status} tone={FORM_TONE[f.status ?? ""]} />
          {f.unpublished_changes && (
            <span className="text-meta text-muted-foreground">{t("dsrf.unpublished")}</span>
          )}
        </span>
      ),
    },
    {
      id: "waiting",
      header: t("dsrf.to_review"),
      numeric: true,
      cell: (f) =>
        waiting(f) ? (
          <Link
            to="/$org/$project/$env/compliance/requests/inbox"
            params={params}
            search={{ form: f.id }}
            className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          >
            {formatNumber(waiting(f))}
          </Link>
        ) : (
          <span className="text-muted-foreground">0</span>
        ),
    },
    {
      id: "sent",
      header: t("dsrf.sent_30d"),
      numeric: true,
      cell: (f) => formatNumber(sent(f)),
    },
    {
      id: "version",
      header: t("dsrf.version"),
      numeric: true,
      defaultHidden: true,
      cell: (f) => f.version || "—",
    },
    {
      id: "published",
      header: t("dsrf.published_at"),
      cell: (f) => <Ago at={f.published_at} />,
    },
  ];
  return (
    <SettingsPage
      title={t("nav.requests")}
      tabs={dsrTabs(params, project)}
      actions={<HideWhenEmpty>{newButton}</HideWhenEmpty>}
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="dsr-forms"
          label={t("dsr.tab_forms")}
          lines={2}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(f) => f.id ?? ""}
          onOpen={(f) => open(f.id)}
          rowActions={(f) => actions(f as DataRequestForm, { publish: true })}
          toolbar={
            <Input
              type="search"
              className="w-56"
              aria-label={t("dsrf.search")}
              placeholder={t("dsrf.search")}
              value={find}
              onChange={(e) => setFind(e.target.value)}
            />
          }
          empty={
            find.trim() ? (
              <EmptyState
                variant="no-results"
                title={t("dsrf.no_match")}
                action={
                  <Button variant="outline" onClick={() => setFind("")}>
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                firstRun
                icon={<FileText aria-hidden />}
                title={t("dsrf.empty")}
                description={t("dsrf.empty_body")}
                action={newButton}
              />
            )
          }
          paging={q}
        />
      )}
      <NameDialog
        title={t("dsrf.new")}
        action={t("dsrf.create")}
        open={creating}
        onOpenChange={setCreating}
        pending={create.isPending}
        onSubmit={(v) => create.mutate({ env_id: env.id, ...v })}
      />
      {dialogs}
    </SettingsPage>
  );
}

const FORM_TONE: Record<string, "success" | "neutral" | "warning"> = {
  published: "success",
  draft: "neutral",
  closed: "warning",
};
