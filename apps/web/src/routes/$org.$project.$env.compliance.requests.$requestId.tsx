// `/compliance/requests/$requestId` (08 §2.5, 06 §5.6): one data subject request with its progress per store
// (dsr.get, polled until it settles), cancel (dsr.cancel), the access export download (dsr.download, audited) and
// the completion report link.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowLeft, Download, FileText } from "lucide-react";
import { useState } from "react";
import { MaybeMasked, StateBadge } from "@/components/compliance/parts";
import {
  ConfirmButton,
  JsonView,
  Loaded,
  Section,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import {
  Progress,
  ProgressIndicator,
  ProgressLabel,
  ProgressTrack,
  ProgressValue,
} from "@/components/ui/progress";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/$requestId")({
  head: () => ({ meta: [{ title: `${t("dsr.request")} · Ket` }] }),
  component: RequestPage,
});

type Request = Schemas["DataSubjectRequest"];

const SETTLED = new Set(["complete", "failed", "canceled"]);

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
    // progress lives in the store tasks: poll until the request settles
    { refetchInterval: (query) => (SETTLED.has(query.state.data?.status ?? "") ? false : 3000) },
  );
  return (
    <SettingsPage
      title={t("dsr.request")}
      description={params.requestId}
      actions={
        <Button
          variant="ghost"
          render={<Link to="/$org/$project/$env/compliance/requests" params={params} />}
        >
          <ArrowLeft aria-hidden />
          {t("dsr.back")}
        </Button>
      }
    >
      <Loaded q={q}>{(r) => <Detail r={r} />}</Loaded>
    </SettingsPage>
  );
}

function Detail({ r }: { r: Request }) {
  const { project, env } = Route.useRouteContext();
  const api = useApi();
  const [downloading, setDownloading] = useState(false);
  const cancel = useSave("dsr.cancel", undefined, t("dsr.canceled"));
  const pct = progressOf(r);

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

  return (
    <>
      <Section
        title={t("dsr.summary")}
        actions={
          <div className="flex flex-wrap gap-2">
            {r.type === "access" && r.export_ready && can(project, "data:export") && (
              <Button size="sm" loading={downloading} onClick={() => void download()}>
                <Download aria-hidden />
                {t("dsr.download")}
              </Button>
            )}
            {r.report_url && (
              <Button
                size="sm"
                variant="outline"
                render={<a href={r.report_url} target="_blank" rel="noreferrer" />}
              >
                <FileText aria-hidden />
                {t("dsr.report")}
              </Button>
            )}
            {cancelable(r) && can(project, "dsr:write") && (
              <ConfirmButton
                label={t("dsr.cancel")}
                title={t("dsr.cancel_title")}
                description={t("dsr.cancel_body")}
                pending={cancel.isPending}
                onConfirm={() => cancel.mutate({ env_id: env.id, id: r.id })}
              />
            )}
          </div>
        }
      >
        <dl className="grid grid-cols-[minmax(9rem,auto)_1fr] gap-x-4 gap-y-2 text-sm">
          <dt className="text-muted-foreground">{t("dsr.type")}</dt>
          <dd>{r.type}</dd>
          <dt className="text-muted-foreground">{t("dsr.status")}</dt>
          <dd>
            <StateBadge state={r.status} />
          </dd>
          <dt className="text-muted-foreground">{t("dsr.subject")}</dt>
          <dd>
            <span className="mr-1 text-muted-foreground text-xs">{r.subject?.kind}</span>
            <MaybeMasked value={r.subject?.value} />
          </dd>
          <dt className="text-muted-foreground">{t("dsr.reference")}</dt>
          <dd>{r.reference ?? "—"}</dd>
          <dt className="text-muted-foreground">{t("dsr.region")}</dt>
          <dd>{r.region ?? "—"}</dd>
          <dt className="text-muted-foreground">{t("dsr.requested_by")}</dt>
          <dd className="font-mono text-xs">{r.requested_by}</dd>
          <dt className="text-muted-foreground">{t("dsr.requested")}</dt>
          <dd>{when(r.requested_at)}</dd>
          <dt className="text-muted-foreground">{t("dsr.deadline")}</dt>
          <dd>{when(r.deadline_at)}</dd>
          <dt className="text-muted-foreground">{t("dsr.logically_done")}</dt>
          <dd>{when(r.logically_done_at)}</dd>
          <dt className="text-muted-foreground">{t("dsr.completed")}</dt>
          <dd>{when(r.completed_at)}</dd>
          {r.type === "access" && (
            <>
              <dt className="text-muted-foreground">{t("dsr.export_expires")}</dt>
              <dd>{r.export_ready ? when(r.export_expires_at) : t("dsr.export_not_ready")}</dd>
            </>
          )}
        </dl>
        {r.error && (
          <p role="alert" className="mt-3 text-destructive-foreground text-sm">
            {r.error}
          </p>
        )}
      </Section>
      <Section title={t("dsr.progress")} description={t("dsr.progress_body")}>
        <Progress value={pct} className="mb-4">
          <div className="flex justify-between">
            <ProgressLabel>{t("dsr.progress")}</ProgressLabel>
            <ProgressValue />
          </div>
          <ProgressTrack>
            <ProgressIndicator />
          </ProgressTrack>
        </Progress>
        {(r.tasks ?? []).length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("dsr.no_tasks")}</p>
        ) : (
          <Table aria-label={t("dsr.tasks")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("dsr.store")}</TableHead>
                <TableHead>{t("dsr.state")}</TableHead>
                <TableHead>{t("dsr.rows")}</TableHead>
                <TableHead>{t("dsr.attempts")}</TableHead>
                <TableHead>{t("dsr.error")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(r.tasks ?? []).map((x) => (
                <TableRow key={x.store}>
                  <TableCell className="font-mono text-xs">{x.store}</TableCell>
                  <TableCell>
                    <StateBadge state={x.state} />
                  </TableCell>
                  <TableCell className="tabular-nums">{x.rows_affected ?? "—"}</TableCell>
                  <TableCell className="tabular-nums">{x.attempts ?? 0}</TableCell>
                  <TableCell className="text-destructive-foreground text-xs">
                    {x.error ?? ""}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </Section>
      <Section title={t("dsr.options")}>
        <JsonView label={t("dsr.options")} value={r.options ?? {}} />
      </Section>
    </>
  );
}
