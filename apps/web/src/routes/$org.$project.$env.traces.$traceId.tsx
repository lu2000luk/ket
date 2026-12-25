// `/traces/$traceId` (12 §6.4): one trace through otel_traces.get: the header's facts (duration, spans, errors,
// services, start), the waterfall with its span drawer, the AI proxy requests and crashes that carry the trace id,
// and the trace's logs (otel_logs.search). The read is federated (21 §4.5): a trace missing here, or missing spans,
// is merged from the peers and federated integrations; the header lists each source with its status and a span from
// another source carries that source's chip, a Cloudflare Worker's span Cloudflare's. A kept request that shares the
// trace id is one click away. A trace an integration holds can be imported into Ket's own tables.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Bot, Bug, ChevronDown, Download, ScrollText } from "lucide-react";
import { Ago, Mono } from "@/components/ai-obs/parts";
import { LogsGrid } from "@/components/otel/parts";
import { SourceChip, sourceLabel } from "@/components/otel/sources";
import { Waterfall, type WaterfallDecor } from "@/components/otel/waterfall";
import { ListRow, Page, PageHeader, Section } from "@/components/page";
import { CLOUDFLARE_CHIP } from "@/components/requests/cloudflare";
import { RequestTraceLink } from "@/components/requests/parts";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { fmtDuration, type LogRecord, type ObsSourceStatus, type Trace } from "@/lib/otel";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/traces/$traceId")({
  component: TracePage,
});

// spans a Worker exported through a Cloudflare destination (28 §4.3)
const WORKER_CHIP: WaterfallDecor = {
  badges: (s) => ("ket.cf.destination" in s.resource ? CLOUDFLARE_CHIP : null),
};

function TracePage() {
  const { org, project, env } = Route.useRouteContext();
  const { traceId } = Route.useParams();
  const params = { org: org.slug, project: project.slug, env: env.slug };
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const q = useOpQuery<Trace>("otel_traces.get", {
    env_id: env.id,
    trace_id: traceId,
    federated: true,
  });
  const logs = useOpPages<{ logs: LogRecord[]; next: string | null }>(
    "otel_logs.search",
    {
      env_id: env.id,
      trace_id: traceId,
      limit: 100,
      // a trace's logs sit around its start; the window is generous for late exporters
      ...(q.data && {
        from: new Date(Date.parse(q.data.start) - 3_600_000).toISOString(),
        to: new Date(Date.parse(q.data.start) + q.data.duration_ms + 3_600_000).toISOString(),
      }),
    },
    { enabled: !!q.data },
  );

  if (q.isError) {
    if (q.error instanceof ApiError && q.error.status === 404)
      return (
        <Page>
          <EmptyState
            variant="no-results"
            title={t("otel.trace_missing")}
            description={t("otel.trace_missing_body")}
          />
        </Page>
      );
    return <QueryError error={q.error} retry={() => q.refetch()} />;
  }
  if (!q.data) return <PageSkeleton />;
  const tr = q.data;
  const root = tr.spans.find((s) => !s.parent_span_id) ?? tr.spans[0];
  const logRows = logs.data?.pages.flatMap((p) => p.logs);
  const linked = (tr.ai_requests?.length ?? 0) + (tr.crashes?.length ?? 0) > 0;
  const sources = tr.sources ?? [];
  const importable = can(project, "integrations:write")
    ? sources.filter((s) => s.type === "integration" && s.status === "ok" && s.items > 0)
    : [];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("otel.traces_title"), href: `${base}/traces` },
          { label: traceId.slice(0, 12) },
        ]}
        title={root?.name ?? traceId}
        description={<Mono>{tr.trace_id}</Mono>}
        meta={
          <>
            {tr.error_count > 0 && (
              <StatusBadge
                tone="error"
                label={t(tr.error_count === 1 ? "otel.n_errors_one" : "otel.n_errors", {
                  n: formatNumber(tr.error_count),
                })}
              />
            )}
            <span className="tabular-nums">{fmtDuration(tr.duration_ms)}</span>
            <span className="tabular-nums">
              {t("otel.n_spans", { n: formatNumber(tr.span_count) })}
            </span>
            <span className="truncate">{tr.services.join(", ")}</span>
            <span title={formatDateTime(tr.start)}>
              <Ago iso={tr.start} />
            </span>
            {sources.length > 1 &&
              sources.map((s) => (
                <span
                  key={s.name}
                  className="inline-flex items-center gap-1"
                  title={s.error ?? undefined}
                >
                  <SourceChip name={s.name} kind={s.type === "local" ? undefined : s.kind} />
                  {s.status !== "ok" && (
                    <span className="text-warning-foreground">{t(`obs.status.${s.status}`)}</span>
                  )}
                </span>
              ))}
          </>
        }
        actions={
          <>
            <RequestTraceLink
              requestId={tr.trace_id}
              around={{ from: tr.start, ms: tr.duration_ms }}
            />
            {importable.length > 0 && (
              <ImportTrace
                envId={env.id}
                traceId={tr.trace_id}
                sources={importable}
                onDone={() => q.refetch()}
              />
            )}
            <Button
              variant="outline"
              render={
                <Link
                  to="/$org/$project/$env/logs"
                  params={params}
                  search={{ trace_id: tr.trace_id } as never}
                />
              }
            >
              <ScrollText aria-hidden />
              {t("otel.view_logs")}
            </Button>
          </>
        }
      />
      {tr.truncated && (
        <Alert variant="warning">
          <AlertDescription>{t("otel.truncated")}</AlertDescription>
        </Alert>
      )}
      <Waterfall trace={tr} decor={WORKER_CHIP} />
      {linked && (
        <div className="grid min-w-0 gap-6 lg:grid-cols-2">
          {tr.ai_requests && tr.ai_requests.length > 0 && can(project, "ai:read") && (
            <Section title={t("otel.ai_requests")}>
              <div data-slot="list" className="flex flex-col">
                {tr.ai_requests.map((r) => (
                  <Link
                    key={r.id}
                    to="/$org/$project/$env/ai/requests/$requestId"
                    params={{ ...params, requestId: r.id }}
                    className="rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
                  >
                    <ListRow
                      icon={<Bot aria-hidden className="size-4 text-muted-foreground" />}
                      title={r.model}
                      secondary={<Mono copy={false}>{r.id}</Mono>}
                      meta={
                        <span className="flex items-center gap-3 text-meta text-muted-foreground">
                          <StatusBadge status={r.status} />
                          {r.latency_ms != null && (
                            <span className="tabular-nums">{fmtDuration(r.latency_ms)}</span>
                          )}
                        </span>
                      }
                    />
                  </Link>
                ))}
              </div>
            </Section>
          )}
          {tr.crashes && tr.crashes.length > 0 && (
            <Section title={t("otel.crashes")}>
              <div data-slot="list" className="flex flex-col">
                {tr.crashes.map((c) => (
                  <Link
                    key={c.id}
                    to="/$org/$project/$env/crashes/$crashId"
                    params={{ ...params, crashId: c.id }}
                    className="rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
                  >
                    <ListRow
                      icon={<Bug aria-hidden className="size-4 text-destructive-foreground" />}
                      title={c.exception_type || c.message}
                      secondary={c.message}
                      meta={<Ago iso={c.ts} className="text-meta text-muted-foreground" />}
                    />
                  </Link>
                ))}
              </div>
            </Section>
          )}
        </div>
      )}
      {logRows && logRows.length > 0 && (
        <Section title={t("otel.trace_logs")}>
          <LogsGrid
            id="otel-trace-logs"
            rows={logRows}
            loading={logs.isPending}
            paging={logs}
            maxHeight="24rem"
            showTrace={false}
            empty={null}
          />
        </Section>
      )}
    </Page>
  );
}

/** Import this trace: copies the spans an integration holds into Ket's own tables (`obs.import_trace`). */
function ImportTrace({
  envId,
  traceId,
  sources,
  onDone,
}: {
  envId: string;
  traceId: string;
  sources: ObsSourceStatus[];
  onDone: () => void;
}) {
  const imp = useOpMutation<{ written: number }>("obs.import_trace", {
    onSuccess: (r) => {
      toast.success(
        r.written > 0 ? t("obs.imported", { n: formatNumber(r.written) }) : t("obs.imported_none"),
      );
      onDone();
    },
    onError: (e) => toast.error(e),
  });
  const run = (source: string) => imp.mutate({ env_id: envId, trace_id: traceId, source });
  if (sources.length === 1)
    return (
      <Button variant="outline" disabled={imp.isPending} onClick={() => run(sources[0].name)}>
        <Download aria-hidden />
        {t("obs.import_trace")}
      </Button>
    );
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" disabled={imp.isPending} />}>
        <Download aria-hidden />
        {t("obs.import_trace")}
        <ChevronDown aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        {sources.map((s) => (
          <MenuItem key={s.name} onClick={() => run(s.name)}>
            {t("obs.import_from", { source: sourceLabel(s.name) })}
          </MenuItem>
        ))}
      </MenuPopup>
    </Menu>
  );
}
