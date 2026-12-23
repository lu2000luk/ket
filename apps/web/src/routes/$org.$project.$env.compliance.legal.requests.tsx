// `/compliance/legal/requests` (22 §13.2, §16.4): agreements customers asked for and objections to changes, what waits
// for a decision first. A row opens its drawer (`?request=lrq_…`); once decided the next one follows.
import { createFileRoute } from "@tanstack/react-router";
import { Inbox } from "lucide-react";
import { MaybeMasked } from "@/components/compliance/parts";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { NoMatch, useLegal } from "@/components/legal/parts";
import {
  RequestDrawer,
  RequestStatus,
  requestFrom,
  useRequestActions,
  useRequestTitle,
} from "@/components/legal/requests";
import { legalTabs } from "@/components/legal/tabs";
import { Ago, SettingsPage } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { useOpAll, useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type LegalRequest, lg, lgOptions, REQUEST_STATUSES } from "@/lib/legal";
import type { PageRow } from "@/lib/legal-page";

interface Search {
  /** what waits for a decision without one; "all" is everything */
  status?: string;
  type?: string;
  page?: string;
  request?: string;
}
const text = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/requests")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    status: text(s.status),
    type: text(s.type),
    page: text(s.page),
    request: text(s.request),
  }),
  head: () => ({ meta: [{ title: `${t("lg.tab_requests")} · Ket` }] }),
  component: RequestsPage,
});

function RequestsPage() {
  const { pid, base, canRead } = useLegal();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const to = (change: Partial<Search>) =>
    void navigate({ search: (s) => ({ ...s, ...change }), replace: true });
  const status = search.status ?? "needs_review";
  const q = useOpPages<{ requests: LegalRequest[]; next: string | null }>(
    "legal_requests.list",
    {
      project_id: pid,
      status: status === "all" ? undefined : status,
      type: search.type,
      page_id: search.page,
      limit: 50,
    },
    { enabled: canRead },
  );
  const pages =
    useOpAll<{ pages: PageRow[] }>(
      "legal_request_pages.list",
      { project_id: pid, limit: 200 },
      { enabled: canRead },
    ).data?.pages ?? [];
  const rows = q.data?.pages.flatMap((p) => p.requests);
  const at = rows?.findIndex((r) => r.id === search.request) ?? -1;
  const show = (id: string | undefined) => to({ request: id });
  const { actions, dialogs } = useRequestActions((id) => {
    if (id !== search.request) return;
    // the decided one leaves the list: the one after it, else the one before
    show(status === "needs_review" ? (rows?.[at + 1] ?? rows?.[at - 1])?.id : id);
  });
  const title = useRequestTitle();
  if (!canRead) return <NoAccess />;
  const columns: Column<LegalRequest>[] = [
    {
      id: "request",
      header: t("lgr.request"),
      className: "min-w-56",
      cell: (r) => (
        <TwoLine primary={title(r)} secondary={pages.find((p) => p.id === r.page_id)?.name} />
      ),
    },
    {
      id: "from",
      header: t("lgr.from"),
      className: "min-w-48 max-w-72",
      cell: (r) =>
        r.masked && !r.party_name ? (
          <MaybeMasked value={null} />
        ) : (
          <TwoLine primary={requestFrom(r) ?? "—"} secondary={r.email} />
        ),
    },
    { id: "status", header: t("lgd.status"), cell: (r) => <RequestStatus status={r.status} /> },
    {
      id: "why",
      header: t("lgr.why"),
      className: "hidden max-w-64 xl:table-cell",
      cell: (r) => (r.reason ? lg("why", r.reason) : "—"),
    },
    { id: "received", header: t("lgr.received"), cell: (r) => <Ago at={r.created_at} /> },
  ];
  const filtered = !!search.type || !!search.page || !!search.status;
  return (
    <SettingsPage title={t("nav.legal")} tabs={legalTabs(base)}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-requests"
          label={t("lg.tab_requests")}
          lines={2}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(r) => r.id}
          onOpen={(r) => show(r.id)}
          rowActions={actions}
          toolbar={
            <>
              <Choice
                label={t("lgd.status")}
                value={status}
                options={[
                  { value: "all", label: t("lg.any_status") },
                  ...lgOptions("rst", REQUEST_STATUSES),
                ]}
                onChange={(v) => to({ status: v === "needs_review" ? undefined : v })}
              />
              <Choice
                label={t("lgd.type")}
                value={search.type ?? ""}
                options={[
                  { value: "", label: t("lg.any_type") },
                  { value: "document", label: t("lgr.document") },
                  { value: "objection", label: t("lgr.objection") },
                ]}
                onChange={(v) => to({ type: v || undefined })}
              />
              <Choice
                label={t("lgr.page")}
                value={search.page ?? ""}
                options={[
                  { value: "", label: t("lgr.any_page") },
                  ...pages.map((p) => ({ value: p.id, label: p.name })),
                ]}
                onChange={(v) => to({ page: v || undefined })}
              />
            </>
          }
          empty={
            filtered ? (
              <NoMatch
                onClear={() => to({ status: undefined, type: undefined, page: undefined })}
              />
            ) : (
              <EmptyState icon={<Inbox aria-hidden />} title={t("lgr.empty")} />
            )
          }
          paging={q}
        />
      )}
      <RequestDrawer
        id={search.request}
        actions={actions}
        onClose={() => show(undefined)}
        onPrev={at > 0 ? () => show(rows?.[at - 1]?.id) : undefined}
        onNext={rows && at >= 0 && at < rows.length - 1 ? () => show(rows[at + 1].id) : undefined}
      />
      {dialogs}
    </SettingsPage>
  );
}
