// `/reports/$reportId/runs/$runId` (02 §10.9, #157): one frozen run as it was delivered: the AI summary with its
// validation state, every tile on the dashboard grid from the frozen document (never re-queried), the fact sheet
// the summary was checked against, and each delivery's outcome. Share creates or revokes the run's public link.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Copy, ExternalLink, Link2, Share2 } from "lucide-react";
import { Fragment, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { Page, PageHeader, Section } from "@/components/page";
import { RunStatus } from "@/components/reports/bits";
import { ReportExportMenu } from "@/components/reports/export-menu";
import { FrozenTiles, NarrativePanel } from "@/components/reports/frozen-run";
import { KIND_ICON } from "@/components/reports/report-editor";
import { EmptyState, NoAccess, NotFound, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { factValue, type ReportRun, windowRange } from "@/lib/reports";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/reports/$reportId/runs/$runId")({
  component: RunPage,
});

function RunPage() {
  const { org, project, env } = Route.useRouteContext();
  const { reportId, runId } = Route.useParams();
  const [sharing, setSharing] = useState(false);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canRead = can(project, "insights:read");
  const canWrite = can(project, "insights:write");
  const input = { env_id: env.id, id: reportId, run_id: runId };
  const run = useOpQuery<ReportRun>("report_runs.get", input, {
    enabled: canRead,
    refetchInterval: (q) => (q.state.data?.status === "running" ? 3000 : false),
  });

  if (!canRead) return <NoAccess />;
  if (run.isError)
    return run.error instanceof ApiError && run.error.status === 404 ? (
      <NotFound />
    ) : (
      <Page>
        <QueryError error={run.error} retry={() => run.refetch()} />
      </Page>
    );
  if (!run.data) return <PageSkeleton />;
  const r = run.data;
  const f = r.frozen;
  const name = f?.report.name ?? reportId;
  const tz = f?.timezone ?? project.timezone;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("nav.reports"), href: `${base}/reports` },
          { label: name, href: `${base}/reports/${reportId}` },
          { label: t("reports.run_of", { date: formatDateTime(r.ran_at) }) },
        ]}
        title={name}
        description={
          windowRange(r.window_from, r.window_to, tz) ?? f?.window.label ?? r.summary.window
        }
        meta={
          <>
            <RunStatus run={r} />
            <span className="tabular-nums" title={r.ran_at}>
              {formatDateTime(r.ran_at)}
            </span>
            <span>{tz}</span>
            <span>
              {r.trigger === "manual" ? t("reports.trigger_manual") : t("reports.trigger_schedule")}
            </span>
            {r.shared && <StatusBadge tone="brand" label={t("reports.shared_badge")} />}
          </>
        }
        actions={
          r.status !== "running" &&
          f && (
            <>
              <ReportExportMenu envId={env.id} reportId={reportId} runId={runId} />
              {canWrite && (
                <Button onClick={() => setSharing(true)}>
                  <Share2 aria-hidden />
                  {t("reports.share")}
                </Button>
              )}
            </>
          )
        }
      />

      {r.status === "running" && (
        <Alert variant="info">
          <AlertDescription>{t("reports.running")}</AlertDescription>
        </Alert>
      )}
      {r.status === "failed" && r.error?.message && (
        <Alert variant="error">
          <AlertTitle>{t("reports.run_failed")}</AlertTitle>
          <AlertDescription>
            <ErrorFix error={r.error} className="text-sm" />
          </AlertDescription>
        </Alert>
      )}
      {r.narrative && <NarrativePanel narrative={r.narrative} status={r.narrative_status} />}
      {r.narrative_status === "unavailable" && (
        <p className="text-meta text-muted-foreground">{t("reports.unavailable")}</p>
      )}

      {f && (
        <Section title={t("reports.tiles")}>
          <FrozenTiles tiles={f.tiles} timeZone={tz} />
        </Section>
      )}

      {f && (
        <div className="grid min-w-0 gap-6 lg:grid-cols-2">
          <Section title={t("reports.facts")} description={t("reports.facts_body")}>
            {f.facts.length ? (
              <div className="overflow-x-auto rounded-xl border">
                <Table aria-label={t("reports.facts")}>
                  <TableHeader>
                    <TableRow>
                      <TableHead>{t("reports.figure")}</TableHead>
                      <TableHead className="text-end">{t("reports.value")}</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {f.facts.map((x, i) => (
                      // biome-ignore lint/suspicious/noArrayIndexKey: facts are positional
                      <TableRow key={i}>
                        <TableCell className="whitespace-normal break-words py-2 leading-snug">
                          {x.label}
                        </TableCell>
                        <TableCell className="w-px text-end tabular-nums" title={String(x.value)}>
                          {factValue(x)}
                        </TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              </div>
            ) : (
              <EmptyState variant="no-results" title={t("reports.facts_empty")} level={2} />
            )}
          </Section>
          <Section title={t("reports.deliveries")}>
            {r.deliveries.length ? (
              <div className="overflow-auto rounded-xl border">
                <Table aria-label={t("reports.deliveries")}>
                  <TableHeader>
                    <TableRow>
                      <TableHead>{t("reports.channel")}</TableHead>
                      <TableHead>{t("reports.target")}</TableHead>
                      <TableHead>{t("reports.status")}</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {r.deliveries.map((d, i) => (
                      // biome-ignore lint/suspicious/noArrayIndexKey: deliveries are positional
                      <Fragment key={i}>
                        <TableRow className={cn(d.error && "border-b-0")}>
                          <TableCell>
                            <span className="flex items-center gap-1.5 [&_svg]:size-3.5 [&_svg]:text-muted-foreground">
                              {KIND_ICON[d.kind as keyof typeof KIND_ICON]}
                              {t(`reports.kind_${d.kind}` as MessageKey)}
                            </span>
                          </TableCell>
                          <TableCell className="whitespace-normal break-all py-2 leading-snug">
                            {d.target ?? "—"}
                          </TableCell>
                          <TableCell className="w-px">
                            <StatusBadge
                              status={d.status === "sent" ? "delivered" : "failed"}
                              label={d.status}
                            />
                          </TableCell>
                        </TableRow>
                        {d.error && (
                          <TableRow>
                            <TableCell
                              colSpan={3}
                              className="whitespace-normal break-words pt-0 pb-2 text-meta text-destructive-foreground leading-snug"
                            >
                              {d.error}
                            </TableCell>
                          </TableRow>
                        )}
                      </Fragment>
                    ))}
                  </TableBody>
                </Table>
              </div>
            ) : (
              <EmptyState variant="no-results" title={t("reports.deliveries_empty")} level={2} />
            )}
          </Section>
        </div>
      )}

      <ShareDialog open={sharing} run={r} input={input} onClose={() => setSharing(false)} />
    </Page>
  );
}

const DAYS = [7, 30, 90, 365];

function ShareDialog({
  open,
  run,
  input,
  onClose,
}: {
  open: boolean;
  run: ReportRun;
  input: { env_id: string; id: string; run_id: string };
  onClose: () => void;
}) {
  const qc = useQueryClient();
  const [days, setDays] = useState(30);
  const [url, setUrl] = useState<string | null>(null);
  const refresh = () => void qc.invalidateQueries({ queryKey: ["report_runs.get"] });
  const share = useOpMutation<{ path: string; expires_at: string }>("report_runs.share", {
    onSuccess: (s) => {
      setUrl(`${window.location.origin}${s.path}`);
      refresh();
    },
    onError: (e) => toast.error(e),
  });
  const unshare = useOpMutation("report_runs.unshare", {
    onSuccess: () => {
      setUrl(null);
      refresh();
      toast.success(t("reports.share_revoked"));
    },
    onError: (e) => toast.error(e),
  });
  const close = () => {
    setUrl(null);
    onClose();
  };

  return (
    <Dialog open={open} onOpenChange={(o) => !o && close()}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle>{t("reports.share_title")}</DialogTitle>
          <DialogDescription>{t("reports.share_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {url ? (
            <div className="flex flex-col gap-1.5">
              <label htmlFor="share-url" className="font-medium text-body">
                {t("reports.share_link")}
              </label>
              <div className="flex gap-2">
                <Input
                  id="share-url"
                  readOnly
                  value={url}
                  className="font-mono"
                  onFocus={(e) => e.target.select()}
                />
                <Button
                  variant="outline"
                  onClick={() =>
                    void navigator.clipboard
                      ?.writeText(url)
                      .then(() => toast.success(t("reports.copied")))
                  }
                >
                  <Copy aria-hidden />
                  {t("reports.copy")}
                </Button>
              </div>
              <p className="text-meta text-muted-foreground">{t("reports.share_once")}</p>
            </div>
          ) : (
            <>
              {run.shared && run.share_expires_at && (
                <Alert variant="info">
                  <Link2 aria-hidden />
                  <AlertDescription>
                    {t("reports.share_live", { date: formatDateTime(run.share_expires_at) })}
                  </AlertDescription>
                </Alert>
              )}
              <div className="flex flex-col gap-1.5">
                <label htmlFor="share-days" className="font-medium text-body">
                  {t("reports.share_days")}
                </label>
                <Select
                  items={DAYS.map((d) => ({
                    value: d,
                    label: t("reports.share_days_n", { n: d }),
                  }))}
                  value={days}
                  onValueChange={(v) => setDays(Number(v))}
                >
                  <SelectTrigger id="share-days" className="w-48">
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {DAYS.map((d) => (
                      <SelectItem key={d} value={d}>
                        {t("reports.share_days_n", { n: d })}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </div>
            </>
          )}
        </DialogPanel>
        <DialogFooter>
          {run.shared && (
            <Button
              variant="ghost"
              className="me-auto text-destructive-foreground"
              loading={unshare.isPending}
              onClick={() => unshare.mutate(input)}
            >
              {t("reports.share_revoke")}
            </Button>
          )}
          {url ? (
            <Button variant="outline" render={<a href={url} target="_blank" rel="noreferrer" />}>
              <ExternalLink aria-hidden />
              {t("reports.open_source")}
            </Button>
          ) : (
            <Button loading={share.isPending} onClick={() => share.mutate({ ...input, days })}>
              {run.shared ? t("reports.share_replace") : t("reports.share_create")}
            </Button>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
