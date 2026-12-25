// `/compliance/requests/$requestId` (08 §2.5, 06 §5.6): one data subject request with its progress per store
// (dsr.get, polled until it settles), cancel (dsr.cancel), the access export download (dsr.download, audited) and
// the completion report link.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Download, FileText } from "lucide-react";
import { type ReactNode, useState } from "react";
import { MaybeMasked, StateBadge } from "@/components/compliance/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Panel } from "@/components/page";
import {
  ConfirmButton,
  ConfirmDialog,
  Facts,
  JsonView,
  Section,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { PageSkeleton, QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import {
  Progress,
  ProgressIndicator,
  ProgressLabel,
  ProgressTrack,
  ProgressValue,
} from "@/components/ui/progress";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpQuery } from "@/lib/api";
import { dsrLabel } from "@/lib/dsr";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/$requestId")({
  head: () => ({ meta: [{ title: `${t("dsr.request")} · Ket` }] }),
  component: RequestPage,
});

type Request = Schemas["DataSubjectRequest"];

const SETTLED = new Set(["complete", "failed", "canceled", "rejected"]);

/** Ket has nothing to run for these requests: members work them outside it. */
const atHand = (r: Pick<Request, "type" | "options">) =>
  r.type === "manual" || r.type === "appeal" || r.options?.manual === true;

/** Members move these on themselves (`dsr.update_status`). Exported for tests. */
export const byHand = (r: Pick<Request, "type" | "status" | "options">) =>
  !SETTLED.has(r.status ?? "") && atHand(r);

/** Mirrors `Ket.Compliance.DSR.cancel`: an objection or restriction is withdrawable until canceled, others only
 * before processing starts. Exported for tests. */
export function cancelable(r: Pick<Request, "type" | "status">): boolean {
  if (r.type === "object" || r.type === "restrict") return r.status !== "canceled";
  return r.status === "received" || r.status === "resolving";
}

/** Share of the request's store tasks that finished (done or skipped), 0..100. Exported for tests. */
export function progressOf(r: Pick<Request, "tasks" | "status">): number {
  // logically_complete still has physical deletes running: only `complete` is forced to 100
  if (r.status === "complete") return 100;
  const tasks = r.tasks ?? [];
  if (tasks.length === 0) return 0;
  const done = tasks.filter((x) => x.state === "done" || x.state === "skipped").length;
  return Math.round((done / tasks.length) * 100);
}

function RequestPage() {
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<Request>(
    "dsr.get",
    { env_id: env.id, id: params.requestId },
    // progress lives in the store tasks: poll until the request settles, unless it waits for a member
    {
      refetchInterval: (query) => {
        const r = query.state.data;
        return SETTLED.has(r?.status ?? "") || (r && byHand(r)) ? false : 3000;
      },
    },
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return <Detail r={q.data} />;
}

type Task = NonNullable<Request["tasks"]>[number];

function Detail({ r }: { r: Request }) {
  const { org, project, env } = Route.useRouteContext();
  const api = useApi();
  const [downloading, setDownloading] = useState(false);
  const cancel = useSave("dsr.cancel", undefined, t("dsr.canceled"));
  const pct = progressOf(r);
  const [end, setEnd] = useState<"complete" | "rejected" | null>(null);
  const [note, setNote] = useState("");
  const finish = useSave("dsr.update_status", undefined, t("dsr.status_saved"));
  const manual = byHand(r) && can(project, "dsr:write");

  async function download() {
    setDownloading(true);
    try {
      const d = await api.op<Schemas["DsrDownloadOutput"]>("dsr.download", {
        env_id: env.id,
        id: r.id,
      });
      if (d.url) globalThis.location.assign(d.url);
    } catch (e) {
      toast.error(e);
    } finally {
      setDownloading(false);
    }
  }

  const columns: Column<Task>[] = [
    {
      id: "store",
      header: t("dsr.store"),
      cell: (x) => <span className="font-mono font-normal text-mono">{x.store}</span>,
    },
    { id: "state", header: t("dsr.state"), cell: (x) => <StateBadge state={x.state} /> },
    {
      id: "rows",
      header: t("dsr.rows"),
      numeric: true,
      cell: (x) => (x.rows_affected == null ? "—" : formatNumber(x.rows_affected)),
    },
    {
      id: "attempts",
      header: t("dsr.attempts"),
      numeric: true,
      cell: (x) => formatNumber(x.attempts ?? 0),
    },
    {
      id: "error",
      header: t("dsr.error"),
      title: (x) => x.error ?? undefined,
      className: "max-w-72",
      cell: (x) => <span className="text-destructive-foreground">{x.error ?? ""}</span>,
    },
  ];

  return (
    <SettingsPage
      title={
        <span className="flex flex-wrap items-baseline gap-x-2">
          {t(`dsr.title.${r.type}` as MessageKey)}
          {r.id && (
            <CopyValue
              value={r.id}
              textClassName="font-mono font-normal text-body text-muted-foreground"
            />
          )}
        </span>
      }
      breadcrumb={[
        {
          label: t("nav.requests"),
          href: `/${org.slug}/${project.slug}/${env.slug}/compliance/requests`,
        },
        { label: r.id ?? t("dsr.request") },
      ]}
      meta={
        <>
          <StateBadge state={r.status} />
          <span>{t("dsr.requested_ago", { ago: when(r.requested_at) })}</span>
          {r.deadline_at && <span>{t("dsr.due", { at: when(r.deadline_at) })}</span>}
        </>
      }
      actions={
        <>
          {r.type === "access" && r.export_ready && can(project, "data:export") && (
            <Button loading={downloading} onClick={() => void download()}>
              <Download aria-hidden />
              {t("dsr.download")}
            </Button>
          )}
          {r.report_url && (
            <Button
              variant="outline"
              render={<a href={r.report_url} target="_blank" rel="noreferrer" />}
            >
              <FileText aria-hidden />
              {t("dsr.report")}
            </Button>
          )}
          {manual && (
            <>
              <Button variant="outline" onClick={() => setEnd("rejected")}>
                {t("dsr.reject")}
              </Button>
              <Button onClick={() => setEnd("complete")}>{t("dsr.complete_manual")}</Button>
            </>
          )}
          {cancelable(r) && can(project, "dsr:write") && (
            <ConfirmButton
              size="default"
              label={t("dsr.cancel")}
              title={t("dsr.cancel_title")}
              description={t("dsr.cancel_body")}
              pending={cancel.isPending}
              onConfirm={() => cancel.mutate({ env_id: env.id, id: r.id })}
            />
          )}
        </>
      }
    >
      {r.error && (
        <Alert variant="error">
          <AlertDescription role="alert">{r.error}</AlertDescription>
        </Alert>
      )}
      <div className="grid grid-cols-1 items-start gap-8 lg:grid-cols-[minmax(0,1fr)_320px]">
        <div className="flex min-w-0 flex-col gap-8">
          {(!atHand(r) || !!r.tasks?.length) && (
            <Section title={t("dsr.progress")} variant="bare">
              <Panel className="p-4">
                <Progress value={pct}>
                  <div className="flex justify-between">
                    <ProgressLabel>{t("dsr.progress")}</ProgressLabel>
                    <ProgressValue />
                  </div>
                  <ProgressTrack>
                    <ProgressIndicator />
                  </ProgressTrack>
                </Progress>
              </Panel>
              <DataGrid
                label={t("dsr.tasks")}
                columns={columns}
                rows={r.tasks ?? []}
                rowKey={(x) => x.store ?? ""}
                controls={false}
                empty={
                  <p className="px-3 py-6 text-center text-muted-foreground">{t("dsr.no_tasks")}</p>
                }
              />
            </Section>
          )}
          <Section title={t("dsr.options")}>
            <JsonView label={t("dsr.options")} value={r.options ?? {}} />
          </Section>
        </div>
        <Section title={t("dsr.summary")}>
          <Facts
            className="grid-cols-1 gap-y-1 [&_dd]:mb-2"
            items={[
              [t("dsr.type"), dsrLabel("t", r.type)],
              [t("dsr.status"), <StateBadge key="s" state={r.status} />],
              [
                t("dsr.subject"),
                <span key="sub" className="flex min-w-0 items-center gap-1.5">
                  <span className="text-meta text-muted-foreground">{r.subject?.kind}</span>
                  <MaybeMasked value={r.subject?.value} />
                </span>,
              ],
              [t("dsr.reference"), r.reference],
              [t("dsr.jurisdiction"), dsrLabel("j", r.jurisdiction)],
              ...(r.submission_id
                ? [
                    [
                      t("dsr.from_form"),
                      <Link
                        key="form"
                        to="/$org/$project/$env/compliance/requests/inbox"
                        params={{ org: org.slug, project: project.slug, env: env.slug }}
                        search={{ status: "all", submission: r.submission_id }}
                        className="rounded-sm font-mono text-mono underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
                      >
                        {r.submission_id}
                      </Link>,
                    ] as [string, ReactNode],
                  ]
                : []),
              ...(typeof r.options?.note === "string"
                ? [[t("dsr.note"), r.options.note] as [string, string]]
                : []),
              [t("dsr.requested_by"), r.requested_by, true],
              [t("dsr.requested"), when(r.requested_at)],
              [t("dsr.deadline"), when(r.deadline_at)],
              [t("dsr.logically_done"), when(r.logically_done_at)],
              [t("dsr.completed"), when(r.completed_at)],
              ...(r.type === "access"
                ? [
                    [
                      t("dsr.export_expires"),
                      r.export_ready ? when(r.export_expires_at) : t("dsr.export_not_ready"),
                    ] as [string, string],
                  ]
                : []),
            ]}
          />
        </Section>
      </div>
      {(["complete", "rejected"] as const).map((status) => (
        <ConfirmDialog
          key={status}
          open={end === status}
          onOpenChange={(o) => !o && setEnd(null)}
          title={status === "complete" ? t("dsr.complete_title") : t("dsr.reject_title")}
          description={status === "complete" ? t("dsr.complete_body") : t("dsr.reject_body")}
          confirmLabel={status === "complete" ? t("dsr.complete_manual") : t("dsr.reject")}
          destructive={status === "rejected"}
          extra={
            <Field>
              <FieldLabel>{t("dsr.note")}</FieldLabel>
              <Textarea
                autoFocus
                rows={3}
                maxLength={4000}
                value={note}
                onChange={(e) => setNote(e.target.value)}
              />
              <FieldDescription>
                {r.contact === "email" ? t("dsr.note_sent") : t("dsr.note_kept")}
              </FieldDescription>
            </Field>
          }
          onConfirm={() =>
            finish.mutateAsync({
              env_id: env.id,
              id: r.id,
              status,
              note: note.trim() || undefined,
            })
          }
        />
      ))}
    </SettingsPage>
  );
}
