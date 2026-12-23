// Cloudflare's half of the request pages (28 §14, #584): the facts of the Edge section (colo, ray id, edge and origin
// status, cache, security, the Worker's outcome and times, protocols), and the Logs view: the Worker's log lines and
// firewall events of the request's ray and trace ids next to Ket's own script logs.
import type { ReactNode } from "react";
import { LogsGrid } from "@/components/otel/parts";
import { SourceChip } from "@/components/otel/sources";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { CopyValue } from "@/components/ui/copy-value";
import { fmtBytes } from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { fmtDuration, type LogRecord } from "@/lib/otel";
import {
  type EdgeHttpLog,
  mergeLogs,
  type RequestTrace,
  type RequestTraceDetail,
  raysOf,
  scriptLogs,
  spanEdge,
  statusTone,
  type TraceEdge,
} from "@/lib/requests";
import { Fact } from "./parts";

const dash = <span className="text-muted-foreground">—</span>;
const num = (v: ReactNode) => <span className="tabular-nums">{v}</span>;

/** Beside a Worker's span; on narrow screens the logo alone, so the span's name keeps its room. */
export const CLOUDFLARE_CHIP = (
  <SourceChip name="Cloudflare" kind="cloudflare" className="max-lg:[&>span]:sr-only" />
);

/** The security action and rule that decided about the request: the HTTP row's, else the newest firewall event's. */
export function securityOf(edge: TraceEdge | null | undefined) {
  const cf = edge?.http_log?.cloudflare;
  const ev = edge?.security?.[0];
  const action = cf?.security_action ?? ev?.action;
  if (!action) return null;
  return {
    action,
    rule: cf?.security_rule ?? ev?.rule ?? cf?.security_rule_id ?? ev?.rule_id ?? null,
    source: cf?.security_source ?? ev?.source ?? null,
  };
}

const failed = (outcome: string) =>
  !["ok", "success", "canceled", "responseStreamDisconnected", "clientDisconnected"].includes(
    outcome,
  );

/** The facts of the Edge section for a request through Cloudflare. */
export function CloudflareFacts({
  trace,
  edge,
}: {
  trace: RequestTrace | null;
  edge: TraceEdge | null | undefined;
}) {
  const log: EdgeHttpLog | null = edge?.http_log ?? null;
  const cf = log?.cloudflare ?? null;
  const worker = edge?.worker ?? null;
  const security = securityOf(edge);
  const colo = log?.edge_region ?? trace?.edge_region;
  // the trace's id keeps the data center, as `cf-ray` showed it to the client
  const ray = trace?.edge_request_id ?? log?.edge_request_id;
  const protos = [log?.downstream_proto, cf?.tls_protocol].filter(Boolean).join(" · ");
  return (
    <>
      {log && (
        <Fact label={t("reqtrace.edge.status")}>
          <span data-edge-status={log.status}>
            <StatusBadge tone={statusTone(log.status)} label={String(log.status)} />
          </span>
        </Fact>
      )}
      {log && (
        <Fact label={t("reqtrace.cf.origin_status")}>
          {cf?.origin_status ? (
            <StatusBadge tone={statusTone(cf.origin_status)} label={String(cf.origin_status)} />
          ) : (
            <span className="text-muted-foreground">
              {t(security ? "reqtrace.cf.not_asked" : "reqtrace.cf.no_origin")}
            </span>
          )}
        </Fact>
      )}
      <Fact label={t("reqtrace.cf.colo")}>{colo || dash}</Fact>
      {/* an edge-only page shows the id in its header */}
      {ray && trace && (
        <Fact label={t("reqtrace.cf.ray")}>
          <CopyValue value={ray} label={t("reqtrace.cf.ray")} />
        </Fact>
      )}
      {log && <Fact label={t("reqtrace.cache")}>{cf?.cache_status ?? dash}</Fact>}
      {security && (
        <Fact label={t("reqtrace.cf.security")}>
          <span title={[security.action, security.source].filter(Boolean).join(" · ")}>
            <StatusBadge tone="warning" label={security.action} />
          </span>
        </Fact>
      )}
      {worker && (
        <>
          <Fact label={t("reqtrace.cf.worker")}>
            {worker.script ? <span title={worker.script}>{worker.script}</span> : dash}
          </Fact>
          <Fact label={t("reqtrace.cf.outcome")}>
            {worker.outcome ? (
              <StatusBadge
                tone={failed(worker.outcome) ? "error" : "success"}
                label={worker.outcome}
              />
            ) : (
              dash
            )}
          </Fact>
          <Fact label={t("reqtrace.cf.cpu")}>
            {worker.cpu_ms == null ? dash : num(fmtDuration(worker.cpu_ms))}
          </Fact>
          <Fact label={t("reqtrace.cf.wall")}>
            {worker.wall_ms == null ? dash : num(fmtDuration(worker.wall_ms))}
          </Fact>
        </>
      )}
      {cf?.ttfb_ms != null && (
        <Fact label={t("reqtrace.cf.ttfb")}>{num(fmtDuration(cf.ttfb_ms))}</Fact>
      )}
      {log && (
        <Fact label={t("reqtrace.edge.protocols")}>
          {protos ? <span title={protos}>{protos}</span> : dash}
        </Fact>
      )}
      {log && (
        <Fact label={t("reqtrace.edge.bytes")}>
          {num(
            t("reqtrace.edge.bytes_value", {
              rx: fmtBytes(log.rx_bytes),
              tx: fmtBytes(log.tx_bytes),
            }),
          )}
        </Fact>
      )}
      {log?.host && (
        <Fact label={t("reqtrace.edge.host")}>
          <span title={log.host}>{log.host}</span>
        </Fact>
      )}
    </>
  );
}

const hasWorker = (d: RequestTraceDetail) => d.spans.some((s) => spanEdge(s) === "cloudflare");

/** Whether the request has a Logs view: a Cloudflare ray or Worker spans (env pages), or recorded script logs. */
export const hasLogs = (d: RequestTraceDetail, envId: string | undefined) =>
  (!!envId && (raysOf(d).length > 0 || hasWorker(d))) || scriptLogs(d.spans, d.trace).length > 0;

type LogsPage = { logs: LogRecord[]; next: string | null };
/** how far a Worker's lines may sit from the request (Logpush stamps the run, not the subrequest) */
const AROUND_MS = 5 * 60_000;

export function RequestLogs({ d, envId }: { d: RequestTraceDetail; envId: string | undefined }) {
  const at = Date.parse(d.trace.ts);
  const range = {
    env_id: envId ?? "",
    limit: 200,
    from: new Date(at - AROUND_MS).toISOString(),
    to: new Date(at + d.trace.duration_us / 1000 + AROUND_MS).toISOString(),
  };
  const [ray, callerRay] = raysOf(d);
  const byRay = (r: string | undefined) => ({
    ...range,
    attributes: [{ key: "cloudflare.ray_id", value: r ?? "" }],
  });
  const o = { staleTime: 60_000, refetchOnWindowFocus: false };
  const reads = [
    useOpQuery<LogsPage>(
      "otel_logs.search",
      { ...range, trace_id: d.trace.trace_id },
      { ...o, enabled: !!envId },
    ),
    useOpQuery<LogsPage>("otel_logs.search", byRay(ray), { ...o, enabled: !!envId && !!ray }),
    useOpQuery<LogsPage>("otel_logs.search", byRay(callerRay), {
      ...o,
      enabled: !!envId && !!callerRay,
    }),
  ];
  const failedRead = reads.find((r) => r.isError);
  if (failedRead)
    return <QueryError error={failedRead.error} retry={() => reads.map((r) => r.refetch())} />;
  const loading = reads.some((r) => r.isLoading);
  const rows = loading
    ? undefined
    : mergeLogs(scriptLogs(d.spans, d.trace), ...reads.map((r) => r.data?.logs ?? []));
  return (
    <LogsGrid
      id="request-logs"
      rows={rows}
      loading={loading}
      maxHeight="32rem"
      showTrace={false}
      empty={<EmptyState title={t("reqtrace.logs_empty")} />}
    />
  );
}
