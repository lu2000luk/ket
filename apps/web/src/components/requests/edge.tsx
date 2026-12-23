// The edge on the request pages, Railway's (27 §11, #568) and Cloudflare's (28 §14, #584): the Edge section of a
// request (edge status next to Ket's, time at the edge vs upstream vs Ket vs the edge queue, the edge's own facts,
// upstream errors, "Open in Railway" or "Open in Cloudflare"), the page of an edge-only request (the HTTP log only),
// and the edge log grid `/requests` shows when it filters by the edge's status or lists edge-only requests.
import { useNavigate } from "@tanstack/react-router";
import { ExternalLink, ShieldAlert, TriangleAlert } from "lucide-react";
import type { ReactNode } from "react";
import { Ago } from "@/components/ai-obs/parts";
import { type Column, DataGrid, type GridPaging } from "@/components/data-grid";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { fmtBytes } from "@/lib/ai-obs";
import { t } from "@/lib/i18n";
import { fmtDuration } from "@/lib/otel";
import {
  type EdgeHttpLog,
  type EdgeKind,
  edgeMismatch,
  fmtUs,
  isRay,
  type RequestTrace,
  shortRailwayId,
  statusTone,
  type TraceEdge,
} from "@/lib/requests";
import { cn } from "@/lib/utils";
import { CloudflareFacts, securityOf } from "./cloudflare";
import { categoryColor } from "./flamegraph";
import { Fact, rayColumn } from "./parts";

const dash = <span className="text-muted-foreground">—</span>;

/** An edge's name. */
export const edgeLabel = (kind: EdgeKind) => t(`reqtrace.edge.kind.${kind}`);

/** A Railway replica: its short id (full id on hover) and its region. */
export function ReplicaChip({ id, region }: { id: string; region?: string | null }) {
  return (
    <span
      className="inline-flex h-5 min-w-0 max-w-full items-center gap-1.5 rounded-sm bg-muted px-1.5 text-micro"
      title={region ? `${id} · ${region}` : id}
      data-replica={id}
    >
      <span className="font-mono">{shortRailwayId(id)}</span>
      {region && <span className="truncate text-muted-foreground">{region}</span>}
    </span>
  );
}

const edgeOnlyChip = (
  <span className="inline-flex h-5 shrink-0 items-center rounded-sm bg-warning/12 px-1.5 font-medium text-micro text-warning-foreground">
    {t("reqtrace.edge.only")}
  </span>
);

/** Where the time went, one bar per leg on a shared scale: at the edge, upstream, in Ket, queued at the edge. */
function Timings({ log, trace }: { log: EdgeHttpLog; trace: RequestTrace | null }) {
  const legs: { key: string; label: string; us: number; fill: string }[] = [
    {
      key: "edge",
      label: t("reqtrace.edge.at_edge"),
      us: log.total_ms * 1000,
      fill: categoryColor("edge"),
    },
    // Cloudflare answered without the origin: no leg
    ...(log.edge_kind === "cloudflare" && !log.upstream_ms
      ? []
      : [
          {
            key: "upstream",
            label: t(
              log.edge_kind === "cloudflare" ? "reqtrace.cf.origin" : "reqtrace.edge.upstream",
            ),
            us: log.upstream_ms * 1000,
            fill: `color-mix(in oklch, ${categoryColor("edge")} 60%, var(--card))`,
          },
        ]),
    ...(trace
      ? [
          {
            key: "ket",
            label: t("reqtrace.edge.ket"),
            us: trace.duration_us,
            fill: categoryColor("ket"),
          },
        ]
      : []),
    // Cloudflare sends no start time unless the zone adds one: 0 says nothing there
    ...(trace?.edge_queue_us != null && (log.edge_kind !== "cloudflare" || trace.edge_queue_us > 0)
      ? [
          {
            key: "queue",
            label: t("reqtrace.edge.queue"),
            us: trace.edge_queue_us,
            fill: categoryColor("queue"),
          },
        ]
      : []),
  ];
  const max = Math.max(1, ...legs.map((l) => l.us));
  return (
    <dl className="grid grid-cols-[minmax(6rem,auto)_minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1.5">
      {legs.map((l) => (
        <div key={l.key} className="contents" data-leg={l.key}>
          <dt className="truncate text-meta text-muted-foreground">{l.label}</dt>
          <span aria-hidden className="h-2 min-w-0 rounded-full bg-gray-200">
            <span
              className="block h-full rounded-full"
              style={{ width: `${Math.max(1, (l.us / max) * 100)}%`, background: l.fill }}
            />
          </span>
          <dd className="text-end text-body tabular-nums">{fmtUs(l.us)}</dd>
        </div>
      ))}
    </dl>
  );
}

/**
 * The Edge section of a request: shown when it came through an edge (`trace.edge_kind`), or for an
 * edge-only request (no trace). Without a stored or fetchable log, the trace's own edge facts and a short note.
 */
export function EdgeSection({
  trace,
  edge,
  connect,
}: {
  trace: RequestTrace | null;
  edge: TraceEdge | null | undefined;
  /** offered while Cloudflare has sent no row of this request */
  connect?: ReactNode;
}) {
  const log = edge?.http_log ?? null;
  const mismatch = !!log && !!trace && edgeMismatch(trace.status, log.status);
  const cf = (edge?.source ?? trace?.edge_kind) === "cloudflare";
  // Cloudflare ended the request itself: said first, with the rule to look for
  const blocked = cf && log?.edge_only ? securityOf(edge) : null;
  return (
    <Section
      title={t("reqtrace.edge.title")}
      data-slot="edge"
      actions={
        edge?.console_url && (
          <Button
            variant="outline"
            size="sm"
            render={<a href={edge.console_url} target="_blank" rel="noreferrer noopener" />}
          >
            <ExternalLink aria-hidden />
            {t(cf ? "reqtrace.cf.open" : "reqtrace.edge.open_railway")}
          </Button>
        )
      }
    >
      {mismatch && log && trace && (
        <Alert variant="warning">
          <TriangleAlert aria-hidden />
          <AlertDescription>
            {t("reqtrace.edge.mismatch", { edge: String(log.status), ket: String(trace.status) })}
          </AlertDescription>
        </Alert>
      )}
      {blocked && (
        <Alert variant="warning">
          <ShieldAlert aria-hidden />
          <AlertDescription>
            {t(blocked.rule ? "reqtrace.cf.stopped_by" : "reqtrace.cf.stopped", {
              action: blocked.action,
              rule: blocked.rule ?? "",
            })}
          </AlertDescription>
        </Alert>
      )}
      <Panel className="flex flex-col gap-4 px-4 py-3">
        {log ? (
          <Timings log={log} trace={trace} />
        ) : (
          <div className="flex min-h-7 flex-wrap items-center justify-between gap-x-4 gap-y-2">
            <p className="min-w-0 text-body text-muted-foreground">
              {t(cf ? "reqtrace.cf.unavailable" : "reqtrace.edge.unavailable")}
            </p>
            {cf && connect}
          </div>
        )}
        <dl className="grid grid-cols-[repeat(auto-fill,minmax(9.5rem,1fr))] gap-x-6 gap-y-3">
          {cf ? (
            <CloudflareFacts trace={trace} edge={edge} />
          ) : (
            <RailwayFacts trace={trace} edge={edge} />
          )}
        </dl>
        {(log?.upstream_errors || log?.response_details) && (
          <div className="flex flex-col gap-2">
            {log.upstream_errors && (
              <Detail label={t("reqtrace.edge.upstream_errors")} tone="error">
                {log.upstream_errors}
              </Detail>
            )}
            {log.response_details && (
              <Detail label={t("reqtrace.edge.response_details")}>{log.response_details}</Detail>
            )}
          </div>
        )}
      </Panel>
    </Section>
  );
}

/** The facts of the Edge section for a request through Railway's edge. */
function RailwayFacts({
  trace,
  edge,
}: {
  trace: RequestTrace | null;
  edge: TraceEdge | null | undefined;
}) {
  const log = edge?.http_log ?? null;
  const region = log?.edge_region ?? trace?.edge_region;
  const replica = log?.replica_id ?? trace?.replica_id;
  const deployment = log?.deployment_id ?? trace?.deployment_id;
  const edgeId = log?.edge_request_id ?? trace?.edge_request_id;
  const protos = [log?.downstream_proto, log?.upstream_proto].filter(Boolean);
  return (
    <>
      {log && (
        <Fact label={t("reqtrace.edge.status")}>
          <span className="inline-flex items-center gap-2" data-edge-status={log.status}>
            {/* a mismatch is stated once, in the alert above */}
            <StatusBadge tone={statusTone(log.status)} label={String(log.status)} />
          </span>
        </Fact>
      )}
      <Fact label={t("reqtrace.edge.region")}>{region || dash}</Fact>
      <Fact label={t("reqtrace.edge.replica")}>
        {replica ? <ReplicaChip id={replica} region={trace?.replica_region} /> : dash}
      </Fact>
      <Fact label={t("reqtrace.edge.deployment")}>
        {deployment ? (
          <span className="font-mono text-mono" title={deployment}>
            {shortRailwayId(deployment)}
          </span>
        ) : (
          dash
        )}
      </Fact>
      {trace?.edge_queue_us != null && !log && (
        <Fact label={t("reqtrace.edge.queue")}>
          <span className="tabular-nums">{fmtUs(trace.edge_queue_us)}</span>
        </Fact>
      )}
      {log && (
        <Fact label={t("reqtrace.edge.protocols")}>
          {protos.length ? <span title={protos.join(" → ")}>{protos.join(" → ")}</span> : dash}
        </Fact>
      )}
      {log && (
        <Fact label={t("reqtrace.edge.bytes")}>
          <span className="tabular-nums">
            {t("reqtrace.edge.bytes_value", {
              rx: fmtBytes(log.rx_bytes),
              tx: fmtBytes(log.tx_bytes),
            })}
          </span>
        </Fact>
      )}
      {log?.upstream_address && (
        <Fact label={t("reqtrace.edge.upstream_address")}>
          <span className="font-mono text-mono" title={log.upstream_address}>
            {log.upstream_address}
          </span>
        </Fact>
      )}
      {log?.host && (
        <Fact label={t("reqtrace.edge.host")}>
          <span title={log.host}>{log.host}</span>
        </Fact>
      )}
      {/* an edge-only page shows the id in its header */}
      {edgeId && trace && (
        <Fact label={t("reqtrace.edge.request_id")}>
          <CopyValue value={edgeId} label={t("reqtrace.edge.request_id")} />
        </Fact>
      )}
    </>
  );
}

function Detail({ label, tone, children }: { label: string; tone?: "error"; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5">
      <span className="text-meta text-muted-foreground">{label}</span>
      <p
        className={cn(
          "whitespace-pre-wrap break-words font-mono text-mono",
          tone === "error" && "text-destructive-foreground",
        )}
      >
        {children}
      </p>
    </div>
  );
}

/** A request Ket never saw (27 §10.2): the edge's HTTP log is all there is. */
export function EdgeOnlyPage({ edge, listHref }: { edge: TraceEdge; listHref: string }) {
  const log = edge.http_log;
  if (!log) return null;
  const id = log.edge_request_id;
  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("reqtrace.title"), href: listHref },
          { label: !isRay(id) && id.length > 14 ? `${id.slice(0, 12)}…` : id },
        ]}
        title={
          <span>
            <span className="text-muted-foreground">{log.method}</span> {log.path}
          </span>
        }
        description={
          <CopyValue
            value={id}
            label={t(isRay(id) ? "reqtrace.cf.ray" : "reqtrace.edge.request_id")}
          />
        }
        meta={
          <>
            <StatusBadge tone={statusTone(log.status)} label={String(log.status)} />
            {log.edge_only && edgeOnlyChip}
            <span className="tabular-nums">{fmtDuration(log.total_ms)}</span>
            <Ago iso={log.ts} />
          </>
        }
      />
      <EdgeSection trace={null} edge={edge} />
    </Page>
  );
}

/** The edge HTTP logs of a `railway_edge.list*` page set (both edges); a kept one opens its request, an edge-only one its log. */
export function EdgeLogsGrid({
  rows,
  loading,
  paging,
  empty,
  toolbar,
  detailBase,
  edgeOnly,
  cloudflare,
}: {
  /** only Cloudflare's rows: the security action instead of the replica, with column choices of its own */
  cloudflare: boolean;
  rows: EdgeHttpLog[] | undefined;
  loading: boolean;
  paging?: GridPaging;
  empty: ReactNode;
  toolbar?: ReactNode;
  detailBase: string;
  /** the list is filtered to edge-only: the chip on every row would say nothing */
  edgeOnly?: boolean;
}) {
  const navigate = useNavigate();
  const href = (l: EdgeHttpLog) =>
    `${detailBase}/${encodeURIComponent(l.request_id ?? l.edge_request_id)}`;
  const max = Math.max(1, ...(rows ?? []).map((r) => r.total_ms));
  const columns: Column<EdgeHttpLog>[] = [
    {
      id: "request",
      header: t("reqtrace.request"),
      className: "min-w-56 lg:min-w-70",
      title: (r) => `${r.method} ${r.path} · ${r.edge_request_id}`,
      cell: (r) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate">
            <span className="text-muted-foreground">{r.method}</span> {r.path}
          </span>
          {r.edge_only && !edgeOnly && edgeOnlyChip}
        </span>
      ),
    },
    {
      id: "status",
      header: t("reqtrace.edge.status"),
      className: "w-28",
      cell: (r) => <StatusBadge tone={statusTone(r.status)} label={String(r.status)} />,
    },
    {
      id: "total",
      header: t("reqtrace.edge.at_edge"),
      numeric: true,
      className: "w-32",
      cell: (r) => (
        <span className="inline-flex items-center justify-end gap-2">
          <span
            aria-hidden
            className="hidden h-1.5 w-10 overflow-hidden rounded-full bg-gray-300 lg:block"
          >
            <span
              className={cn(
                "block h-full rounded-full",
                r.status >= 500 ? "bg-destructive" : "bg-gray-700",
              )}
              style={{ width: `${Math.max(2, (r.total_ms / max) * 100)}%` }}
            />
          </span>
          {fmtDuration(r.total_ms)}
        </span>
      ),
    },
    {
      id: "upstream",
      header: t("reqtrace.edge.upstream"),
      numeric: true,
      className: "hidden w-24 xl:table-cell",
      // Cloudflare answered without asking the origin
      cell: (r) =>
        r.edge_kind === "cloudflare" && !r.upstream_ms ? dash : fmtDuration(r.upstream_ms),
    },
    {
      id: "region",
      header: t("reqtrace.edge.region"),
      className: "hidden w-32 lg:table-cell",
      title: (r) => r.edge_region ?? undefined,
      cell: (r) => (r.edge_region ? <span className="truncate">{r.edge_region}</span> : dash),
    },
    {
      id: "replica",
      header: t("reqtrace.edge.replica"),
      className: "hidden w-28 xl:table-cell",
      defaultHidden: cloudflare,
      cell: (r) => (r.replica_id ? <ReplicaChip id={r.replica_id} /> : dash),
    },
    {
      id: "security",
      header: t("reqtrace.cf.security"),
      className: "w-32",
      defaultHidden: !cloudflare,
      title: (r) => r.cloudflare?.security_rule ?? undefined,
      cell: (r) =>
        r.cloudflare?.security_action ? (
          <span className="truncate">{r.cloudflare.security_action}</span>
        ) : (
          dash
        ),
    },
    rayColumn((r) => (r.edge_kind === "cloudflare" ? r.edge_request_id : null)),
    {
      id: "errors",
      header: t("reqtrace.edge.upstream_errors"),
      className: "hidden w-44 2xl:table-cell",
      title: (r) => r.upstream_errors ?? undefined,
      cell: (r) =>
        r.upstream_errors ? (
          <span className="truncate font-mono text-destructive-foreground text-mono">
            {r.upstream_errors}
          </span>
        ) : (
          dash
        ),
    },
    {
      id: "time",
      header: t("reqtrace.time"),
      className: "w-28",
      cell: (r) => <Ago iso={r.ts} className="text-muted-foreground" />,
    },
  ];
  return (
    <DataGrid
      id={cloudflare ? "edge-logs-cloudflare" : "edge-logs"}
      label={t("reqtrace.edge.logs")}
      columns={columns}
      rows={rows}
      rowKey={(r) => r.edge_request_id}
      loading={loading}
      onOpen={(r) => void navigate({ to: href(r) as "/" })}
      rowActions={(r) => [
        copyAction(
          "copy-edge-id",
          t(r.edge_kind === "cloudflare" ? "reqtrace.cf.copy_ray" : "reqtrace.edge.copy_id"),
          r.edge_request_id,
        ),
      ]}
      toolbar={toolbar}
      empty={empty}
      paging={paging}
    />
  );
}
