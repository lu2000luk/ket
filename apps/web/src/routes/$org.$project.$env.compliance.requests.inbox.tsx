// `/compliance/requests/inbox` (14 §15): what people sent with a data request form, what waits for a decision first.
// A row opens its drawer (`?submission=dss_…`), where it is accepted, rejected or asked about; the next one follows.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Inbox } from "lucide-react";
import { SubmissionDrawer, useSubmissionActions } from "@/components/compliance/dsr-inbox";
import { dsrTabs } from "@/components/compliance/dsr-tabs";
import { DsrStatus, Due } from "@/components/compliance/parts";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, SettingsPage } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useOpAll, useOpPages } from "@/lib/data";
import {
  DSR_TYPES,
  dsrLabel,
  dsrOptions,
  SUBMISSION_STATUSES,
  type Submission,
  undecided,
} from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

interface Search {
  /** "open" (the default) is what waits for a decision, "all" everything */
  status?: string;
  type?: string;
  form?: string;
  submission?: string;
}

const text = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/inbox")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    status: text(s.status),
    type: text(s.type),
    form: text(s.form),
    submission: text(s.submission),
  }),
  head: () => ({ meta: [{ title: `${t("dsr.tab_inbox")} · Ket` }] }),
  component: InboxPage,
});

function InboxPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const canRead = can(project, "dsr:read");
  const canForms = can(project, "compliance:read");
  const status = search.status ?? "open";
  const to = (change: Partial<Search>) =>
    void navigate({ search: (s) => ({ ...s, ...change }), replace: true });
  const q = useOpPages<Schemas["DsrSubmissionsListOutput"]>(
    "dsr_submissions.list",
    {
      env_id: env.id,
      ...(status === "open" ? { undecided: true } : status === "all" ? {} : { status }),
      type: search.type,
      form_id: search.form,
      limit: 50,
    },
    { enabled: canRead },
  );
  const formsQ = useOpAll<Schemas["DsrFormsListOutput"]>(
    "dsr_forms.list",
    { env_id: env.id, limit: 200 },
    { enabled: canForms },
  );
  const forms = formsQ.data?.forms ?? [];
  const formName = (id: string | undefined) => forms.find((f) => f.id === id)?.name ?? id ?? "";
  const rows = q.data?.pages.flatMap((p) => p.submissions ?? []);
  const at = rows?.findIndex((r) => r.id === search.submission) ?? -1;
  const show = (id: string | undefined) => to({ submission: id });
  const { actions, dialogs } = useSubmissionActions({
    envId: env.id,
    canWrite: can(project, "dsr:write"),
    // a decided one leaves the list: the drawer goes on with the next, or closes after the last
    onDecided: (id) => {
      if (search.submission !== id || status !== "open" || !rows) return;
      const i = rows.findIndex((r) => r.id === id);
      show((rows[i + 1] ?? rows[i - 1])?.id);
    },
  });
  if (!canRead) return <NoAccess />;
  const filtered = !!search.status || !!search.type || !!search.form;

  const columns: Column<Submission>[] = [
    {
      id: "request",
      header: t("dsri.request"),
      className: "min-w-40",
      cell: (s) => (
        <Link
          to="."
          search={(old) => ({ ...old, submission: s.id })}
          className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
        >
          {dsrLabel("t", s.type)}
        </Link>
      ),
    },
    {
      id: "status",
      header: t("dsri.status"),
      cell: (s) => <DsrStatus status={s.status} waiting={s.waiting_for_reply} />,
    },
    {
      id: "deadline",
      header: t("dsr.deadline"),
      cell: (s) => <Due at={undecided(s.status) ? s.deadline_at : null} />,
    },
    {
      id: "why",
      header: t("dsri.why"),
      className: "max-w-72",
      title: (s) => s.reason ?? undefined,
      cell: (s) =>
        s.reason ? (
          <span className="block truncate first-letter:uppercase">{s.reason}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "jurisdiction",
      header: t("dsr.jurisdiction"),
      cell: (s) => dsrLabel("j", s.jurisdiction),
    },
    {
      id: "form",
      header: t("dsri.form"),
      defaultHidden: forms.length < 2,
      cell: (s) => formName(s.form_id),
    },
    { id: "received", header: t("dsri.received"), cell: (s) => <Ago at={s.submitted_at} /> },
  ];

  return (
    <SettingsPage title={t("nav.requests")} tabs={dsrTabs(params, project)}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="dsr-inbox"
          label={t("dsr.tab_inbox")}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(s) => s.id ?? ""}
          onOpen={(s) => show(s.id)}
          rowActions={(s) => actions(s)}
          toolbar={
            <>
              <Choice
                label={t("dsri.status")}
                value={status}
                options={[
                  { value: "open", label: t("dsri.open") },
                  { value: "all", label: t("dsri.all") },
                  ...dsrOptions("s", SUBMISSION_STATUSES),
                ]}
                onChange={(v) => to({ status: v === "open" ? undefined : v })}
              />
              <Choice
                label={t("dsr.type")}
                value={search.type ?? ""}
                options={[{ value: "", label: t("dsr.all_types") }, ...dsrOptions("t", DSR_TYPES)]}
                onChange={(v) => to({ type: v || undefined })}
              />
              {(forms.length > 1 || search.form) && (
                <Choice
                  label={t("dsri.form")}
                  value={search.form ?? ""}
                  options={[
                    { value: "", label: t("dsri.all_forms") },
                    ...forms.map((f) => ({ value: f.id ?? "", label: f.name ?? "" })),
                    ...(search.form && !forms.some((f) => f.id === search.form)
                      ? [{ value: search.form, label: search.form }]
                      : []),
                  ]}
                  onChange={(v) => to({ form: v || undefined })}
                />
              )}
            </>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("dsri.no_match")}
                action={
                  <Button
                    variant="outline"
                    onClick={() => to({ status: undefined, type: undefined, form: undefined })}
                  >
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                icon={<Inbox aria-hidden />}
                title={t("dsri.empty")}
                description={formsQ.data && forms.length === 0 ? t("dsri.empty_body") : undefined}
                action={
                  canForms &&
                  formsQ.data &&
                  forms.length === 0 && (
                    <Button
                      variant="outline"
                      render={
                        <Link to="/$org/$project/$env/compliance/requests/forms" params={params} />
                      }
                    >
                      {t("dsri.set_up")}
                    </Button>
                  )
                }
              />
            )
          }
          paging={q}
        />
      )}
      <SubmissionDrawer
        envId={env.id}
        id={search.submission}
        actions={actions}
        onClose={() => show(undefined)}
        onPrev={rows && at > 0 ? () => show(rows[at - 1].id) : undefined}
        onNext={rows && at >= 0 && at < rows.length - 1 ? () => show(rows[at + 1].id) : undefined}
      />
      {dialogs}
    </SettingsPage>
  );
}
