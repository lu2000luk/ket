// OpenTelemetry building blocks (12 §6.4): the traces grid (`/traces`, the user page's Traces tab), the log grid and
// its drawer (`/logs`, a trace's logs), the OTLP endpoint snippet of the first-run states, the user page's Traces tab.
import { Link, useNavigate, useParams } from "@tanstack/react-router";
import { ExternalLink, Sparkles } from "lucide-react";
import { useState } from "react";
import { Ago, Mono, useBounds } from "@/components/ai-obs/parts";
import { type Column, DataGrid, type GridPaging, TwoLine } from "@/components/data-grid";
import { AttributesSection } from "@/components/otel/attributes";
import { SourceChip } from "@/components/otel/sources";
import { FactsList } from "@/components/page";
import { EmptyState } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { writeClipboard } from "@/components/ui/copy-value";
import { JsonInspector, JsonText } from "@/components/ui/json-inspector";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import {
  fmtDuration,
  type LogRecord,
  type ObsSource,
  severityTone,
  type TraceSummary,
  type TracesPage,
} from "@/lib/otel";
import { toast } from "@/lib/toast";

type EnvParams = { org: string; project: string; env: string };

/** `OTEL_EXPORTER_OTLP_ENDPOINT` for this install: the action of the first-run empty states. */
/**
 * The prompt for an AI coding agent that wires OpenTelemetry traces, logs and metrics of the user's app to this
 * instance: the OTLP/HTTP base and signal paths, the auth header (a key placeholder: the agent never sees a key) and a
 * service name hint from the project and environment.
 */
export function otelSetupPrompt(origin: string, project: string, env: string): string {
  const base = `${origin}/otlp`;
  return `Set up OpenTelemetry in this codebase so it sends traces, logs and metrics to my Ket instance.

- Use the official OpenTelemetry SDK for this language and its OTLP/HTTP exporters (protocol http/protobuf; http/json also works). Do not use gRPC.
- Endpoint (base for all signals): ${base}
  - Traces: ${base}/v1/traces
  - Logs: ${base}/v1/logs
  - Metrics: ${base}/v1/metrics
- Auth header on every export: Authorization: Bearer <KET_KEY>
  Read the key from an environment variable (KET_OTLP_KEY); never hard-code it. Use a Ket secret key (ket_sk_…) on servers; metrics need a secret key, a publishable key (ket_pk_…) only covers browser traces and logs.
- Standard env vars work too: OTEL_EXPORTER_OTLP_ENDPOINT=${base}, OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf, OTEL_EXPORTER_OTLP_HEADERS=Authorization=Bearer%20<KET_KEY>
- Set the resource attribute service.name (suggested: "${project}-api" or the app's own name) and deployment.environment.name="${env}".
- Enable automatic instrumentation for the HTTP server, outbound HTTP clients and the database driver, bridge the existing logger to the OTel logs SDK (keep trace and span ids on log records), and export runtime metrics.
- Use batch processors, flush on shutdown, and gzip compression.
- Add the env vars to the example env file and the README, then tell me how to verify that spans arrive.`;
}

/** `children`: other ways in, beside the prompt. */
export function OtlpSnippet({ children }: { children?: React.ReactNode }) {
  const params = useParams({ strict: false }) as Partial<EnvParams>;
  const origin = typeof window === "undefined" ? "" : window.location.origin;
  const copyPrompt = () =>
    void writeClipboard(
      otelSetupPrompt(origin, params.project ?? "app", params.env ?? "production"),
    ).then(
      () => toast.success(t("otel.prompt_copied")),
      () => toast.error(new Error(t("json.copy_failed"))),
    );
  return (
    <div className="flex max-w-full flex-col items-center gap-3">
      <code className="flex max-w-full flex-col break-all rounded-md border bg-muted px-2 py-1 text-start font-mono text-mono">
        <span>
          OTEL_EXPORTER_OTLP_ENDPOINT={origin}
          /otlp
        </span>
        <span>OTEL_EXPORTER_OTLP_HEADERS=Authorization=Bearer &lt;key&gt;</span>
      </code>
      <div className="flex flex-wrap justify-center gap-2">
        <Button size="sm" variant="outline" onClick={copyPrompt}>
          <Sparkles aria-hidden />
          {t("otel.copy_prompt")}
        </Button>
        {children}
      </div>
    </div>
  );
}

/** A trace's root span: its name over its service. */
function RootCell({ t: tr }: { t: TraceSummary }) {
  return (
    <TwoLine
      primary={tr.root_name || <span className="text-muted-foreground">{tr.trace_id}</span>}
      secondary={tr.root_service || "—"}
    />
  );
}

/** The traces of a list Op page set; a row opens the trace page. */
export function TracesGrid({
  id,
  rows,
  loading,
  paging,
  empty,
  toolbar,
  showUser = true,
  sources,
}: {
  id: string;
  rows: TraceSummary[] | undefined;
  loading: boolean;
  paging?: GridPaging;
  empty: React.ReactNode;
  toolbar?: React.ReactNode;
  showUser?: boolean;
  /** federated rows: a Source column (the sources give each chip its logo) */
  sources?: ObsSource[];
}) {
  const params = useParams({ strict: false }) as EnvParams;
  const navigate = useNavigate();
  const columns: Column<TraceSummary>[] = [
    {
      id: "root",
      header: t("otel.root"),
      cell: (r) => <RootCell t={r} />,
      title: (r) => r.root_name,
    },
    {
      id: "duration",
      header: t("otel.duration"),
      numeric: true,
      cell: (r) => fmtDuration(r.duration_ms),
      className: "w-28",
    },
    {
      id: "spans",
      header: t("otel.spans"),
      numeric: true,
      cell: (r) => formatNumber(r.span_count),
      className: "w-20",
    },
    {
      id: "errors",
      header: t("otel.errors"),
      cell: (r) =>
        r.error_count > 0 ? (
          <StatusBadge tone="error" label={formatNumber(r.error_count)} />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
      className: "w-24",
    },
    ...(showUser
      ? [
          {
            id: "user",
            header: t("otel.user"),
            cell: (r: TraceSummary) =>
              r.user_id ? (
                <Link
                  to="/$org/$project/$env/users/$userId"
                  params={{ ...params, userId: r.user_id }}
                  className="truncate font-mono text-mono underline-offset-2 hover:underline"
                  onClick={(e) => e.stopPropagation()}
                >
                  {r.user_id}
                </Link>
              ) : (
                <span className="text-muted-foreground">—</span>
              ),
            defaultHidden: true,
          } satisfies Column<TraceSummary>,
        ]
      : []),
    {
      id: "trace",
      header: t("otel.trace"),
      cell: (r) => <Mono copy={false}>{r.trace_id.slice(0, 12)}</Mono>,
      title: (r) => r.trace_id,
      defaultHidden: true,
    },
    ...(sources ? [sourceColumn<TraceSummary>(sources)] : []),
    {
      id: "start",
      header: t("otel.start"),
      cell: (r) => <Ago iso={r.start} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  return (
    <DataGrid
      id={id}
      label={t("otel.traces_title")}
      columns={columns}
      rows={rows}
      rowKey={(r) => r.trace_id}
      loading={loading}
      lines={2}
      onOpen={(r) =>
        void navigate({
          to: "/$org/$project/$env/traces/$traceId",
          params: { ...params, traceId: r.trace_id },
        })
      }
      toolbar={toolbar}
      empty={empty}
      paging={paging}
    />
  );
}

/** The Source column of federated rows. */
function sourceColumn<R extends { source?: string }>(sources: ObsSource[]): Column<R> {
  const kinds = new Map(sources.map((s) => [s.name, s.kind]));
  return {
    id: "source",
    header: t("otel.source"),
    cell: (r) =>
      r.source ? (
        <SourceChip name={r.source} kind={r.source === "local" ? undefined : kinds.get(r.source)} />
      ) : (
        <span className="text-muted-foreground">—</span>
      ),
    title: (r) => r.source,
    className: "w-32",
  };
}

/** Log records in a grid; a row opens the log drawer. */
export function LogsGrid({
  id,
  rows,
  loading,
  paging,
  empty,
  toolbar,
  maxHeight,
  showTrace = true,
  sources,
}: {
  id: string;
  rows: LogRecord[] | undefined;
  loading: boolean;
  paging?: GridPaging;
  empty: React.ReactNode;
  toolbar?: React.ReactNode;
  maxHeight?: string;
  showTrace?: boolean;
  /** federated rows: a Source column */
  sources?: ObsSource[];
}) {
  const [open, setOpen] = useState<number | null>(null);
  const columns: Column<LogRecord>[] = [
    {
      id: "time",
      header: t("otel.time"),
      cell: (r) => (
        <time
          dateTime={r.ts}
          title={formatDateTime(r.ts)}
          className="text-muted-foreground tabular-nums"
        >
          {new Date(r.ts).toLocaleTimeString(undefined, {
            hour: "2-digit",
            minute: "2-digit",
            second: "2-digit",
            hour12: false,
            fractionalSecondDigits: 3,
          })}
        </time>
      ),
      className: "w-32",
    },
    {
      id: "severity",
      header: t("otel.severity"),
      // dot + text: the same bordered badge on every row is noise
      cell: (r) => (
        <StatusBadge
          tone={severityTone(r.severity)}
          label={r.severity}
          className="border-0 px-0 font-normal"
        />
      ),
      className: "w-24",
    },
    {
      id: "service",
      header: t("otel.service"),
      cell: (r) => r.service || "—",
      className: "w-36",
    },
    {
      id: "body",
      header: t("otel.body"),
      cell: (r) => <span className="truncate font-mono text-mono">{r.body}</span>,
      title: (r) => r.body,
    },
    ...(showTrace
      ? [
          {
            id: "trace",
            header: t("otel.trace"),
            cell: (r: LogRecord) =>
              r.trace_id ? (
                <Mono copy={false}>{r.trace_id.slice(0, 12)}</Mono>
              ) : (
                <span className="text-muted-foreground">—</span>
              ),
            title: (r: LogRecord) => r.trace_id ?? undefined,
            className: "w-32",
            defaultHidden: true,
          } satisfies Column<LogRecord>,
        ]
      : []),
    ...(sources ? [sourceColumn<LogRecord>(sources)] : []),
  ];
  const list = rows ?? [];
  const index = (r: LogRecord) => list.indexOf(r);
  return (
    <>
      <DataGrid
        id={id}
        label={t("otel.logs_title")}
        columns={columns}
        rows={rows}
        rowKey={(r) => `${r.ts}-${index(r)}`}
        loading={loading}
        onOpen={(r) => setOpen(index(r))}
        toolbar={toolbar}
        empty={empty}
        paging={paging}
        maxHeight={maxHeight}
      />
      <LogDrawer
        log={open == null ? null : (list[open] ?? null)}
        onClose={() => setOpen(null)}
        onPrev={open != null && open > 0 ? () => setOpen(open - 1) : undefined}
        onNext={open != null && open < list.length - 1 ? () => setOpen(open + 1) : undefined}
      />
    </>
  );
}

function LogDrawer({
  log,
  onClose,
  onPrev,
  onNext,
}: {
  log: LogRecord | null;
  onClose: () => void;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const params = useParams({ strict: false }) as EnvParams;
  return (
    <Sheet open={!!log} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" size="md">
        {log && (
          <>
            <SheetHeader onPrev={onPrev} onNext={onNext}>
              <SheetTitle className="flex min-w-0 items-center gap-2">
                <StatusBadge tone={severityTone(log.severity)} label={log.severity} />
                <span className="truncate">{log.event_name ?? log.service}</span>
              </SheetTitle>
              <SheetDescription className="text-meta">{formatDateTime(log.ts)}</SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6 overflow-y-auto">
              <div className="whitespace-pre-wrap break-words rounded-xl border bg-muted/40 p-3 font-mono text-mono">
                <JsonText text={log.body} label={t("otel.body")} />
              </div>
              <FactsList
                facts={[
                  { label: t("otel.event_name"), value: log.event_name ?? "—" },
                  { label: t("otel.service"), value: log.service || "—" },
                  { label: t("otel.scope"), value: log.scope ?? "—" },
                  {
                    label: t("otel.trace_link"),
                    value: log.trace_id ? (
                      <Link
                        to="/$org/$project/$env/traces/$traceId"
                        params={{ ...params, traceId: log.trace_id }}
                        className="font-mono text-mono underline-offset-2 hover:underline"
                      >
                        {log.trace_id}
                      </Link>
                    ) : (
                      "—"
                    ),
                  },
                  { label: t("otel.span_id"), value: log.span_id ?? "", mono: true },
                  { label: t("otel.distinct_id"), value: log.distinct_id ?? "", mono: true },
                  {
                    label: t("otel.user"),
                    value: log.user_id ? (
                      <Link
                        to="/$org/$project/$env/users/$userId"
                        params={{ ...params, userId: log.user_id }}
                        className="font-mono text-mono underline-offset-2 hover:underline"
                      >
                        {log.user_id}
                      </Link>
                    ) : (
                      "—"
                    ),
                  },
                ]}
              />
              <AttributesSection title={t("otel.attributes")} attributes={log.attributes} />
              <section className="flex flex-col gap-2">
                <h3 className="text-meta text-muted-foreground">{t("otel.resource")}</h3>
                <JsonInspector value={log.resource} label={t("otel.resource")} expandDepth={0} />
              </section>
              {log.trace_id && (
                <Button
                  variant="outline"
                  className="self-start"
                  render={
                    <Link
                      to="/$org/$project/$env/traces/$traceId"
                      params={{ ...params, traceId: log.trace_id }}
                    />
                  }
                >
                  <ExternalLink aria-hidden />
                  {t("otel.open_trace")}
                </Button>
              )}
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

/** The no-results state of a filtered list, with Clear all. */
export function NoMatch({ title, onClear }: { title: string; onClear: () => void }) {
  return (
    <EmptyState
      variant="no-results"
      title={title}
      action={
        <Button size="sm" variant="outline" onClick={onClear}>
          {t("filter.clear_all")}
        </Button>
      }
    />
  );
}

/** The user page's Traces tab: the last 30 days of traces that carry this user (otel_traces.list by user_id). */
export function UserTraces({ envId, userId }: { envId: string; userId: string }) {
  const { from } = useBounds("30d");
  const pages = useOpPages<TracesPage>(
    "otel_traces.list",
    { env_id: envId, user_id: userId, from, limit: 50 },
    { enabled: userId.startsWith("usr_") },
  );
  return (
    <TracesGrid
      id="user-traces"
      rows={pages.data?.pages.flatMap((p) => p.traces)}
      loading={pages.isPending}
      paging={pages}
      showUser={false}
      empty={<EmptyState title={t("otel.user_traces_empty")} />}
    />
  );
}
