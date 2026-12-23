// One kept request (13 §19 `/requests/$requestId`, `/admin/requests/$requestId`): the facts header with one chip per
// linked record the viewer may open, the flamegraph (or the #237 waterfall) with the critical path, cached and
// post-response marks and a span drawer, and the follow-up work that ran after the request. A request through an edge
// (Railway, Cloudflare) gets the Edge section and edge bars in the waterfall, one a Worker made or served the Worker's
// spans and log lines too; an edge id Ket never saw opens its HTTP log (27 §11, 28 §14).
import { Link } from "@tanstack/react-router";
import { ClipboardCopy } from "lucide-react";
import { type ReactNode, useMemo, useState } from "react";
import { Ago } from "@/components/ai-obs/parts";
import { useUrlFilter } from "@/components/filter-bar";
import { SourceChip } from "@/components/otel/sources";
import { HATCH, Waterfall, type WaterfallDecor } from "@/components/otel/waterfall";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { type OpName, useApi, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import type { Trace } from "@/lib/otel";
import { regionName } from "@/lib/railway-nodes";
import {
  asOtelSpans,
  categoryOf,
  criticalPath,
  fmtUs,
  idKind,
  isRay,
  ketSpans,
  type ReqSpan,
  type RequestTraceDetail,
  remoteNode,
  responseEnd,
  rootOf,
  SPAN_CATEGORIES,
  spanEdge,
  spanLink,
  statusTone,
  type TraceEdge,
  waterfallSpans,
} from "@/lib/requests";
import { toast } from "@/lib/toast";
import { CLOUDFLARE_CHIP, hasLogs, RequestLogs } from "./cloudflare";
import { EdgeOnlyPage, EdgeSection } from "./edge";
import { RequestExportMenu } from "./export-menu";
import { cachedStyle, categoryFill, ERROR_FILL, Flamegraph } from "./flamegraph";
import { Fact, FollowUp, keepLabel, LinkChips, notKept, RequestSpanDrawer } from "./parts";

const dash = <span className="text-muted-foreground">—</span>;

/** The customer's span that called Ket: its service and name (a link to the federated trace), duration and source. */
function CalledFrom({
  parent,
  href,
}: {
  parent: NonNullable<RequestTraceDetail["customer_parent"]>;
  href: string | null;
}) {
  const label = (
    <>
      {parent.service && <span className="text-muted-foreground">{parent.service} </span>}
      {parent.name}
    </>
  );
  return (
    <span className="flex min-w-0 items-center gap-2" title={`${parent.service} ${parent.name}`}>
      {href ? (
        <Link to={href as "/"} className="min-w-0 truncate underline-offset-2 hover:underline">
          {label}
        </Link>
      ) : (
        <span className="min-w-0 truncate">{label}</span>
      )}
      <span className="shrink-0 text-muted-foreground tabular-nums">
        {fmtUs(parent.duration_us)}
      </span>
      <SourceChip name={parent.source} />
    </span>
  );
}

/** The categories present (pastel; the critical path is the stronger shade of each), then the marks. */
function Legend({ spans }: { spans: RequestTraceDetail["spans"] }) {
  const sw = "inline-block h-2.5 w-4 shrink-0 rounded-[2px]";
  const present = new Set(spans.map(categoryOf));
  return (
    <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-meta text-muted-foreground">
      {SPAN_CATEGORIES.filter((c) => present.has(c)).map((c) => (
        <span key={c} className="inline-flex items-center gap-1.5" data-category={c}>
          <span aria-hidden className={sw} style={{ background: categoryFill(c, false) }} />
          {t(`reqtrace.category.${c}`)}
        </span>
      ))}
      <span className="inline-flex items-center gap-1.5">
        <span
          aria-hidden
          className={sw}
          style={{
            background: categoryFill(present.has("ket") ? "ket" : ([...present][0] ?? "ket"), true),
          }}
        />
        {t("reqtrace.critical_path")}
      </span>
      <span className="inline-flex items-center gap-1.5">
        <span aria-hidden className={sw} style={cachedStyle("var(--gray-600)")} />
        {t("reqtrace.cached")}
      </span>
      <span className="inline-flex items-center gap-1.5">
        <span
          aria-hidden
          className={`${sw} ring-1 ring-destructive ring-inset`}
          style={{ background: ERROR_FILL }}
        />
        {t("reqtrace.error")}
      </span>
      <span className="inline-flex items-center gap-1.5">
        <span
          aria-hidden
          className={sw}
          style={{
            backgroundColor: "var(--gray-400)",
            backgroundImage: HATCH,
          }}
        />
        {t("reqtrace.after_response")}
      </span>
      <span className="inline-flex items-center gap-1.5">
        <span aria-hidden className="h-3 border-foreground/60 border-s border-dashed" />
        {t("reqtrace.response_sent")}
      </span>
    </div>
  );
}

export function RequestDetailPage({
  op,
  input,
  id,
  base,
  listHref,
  userHref,
  exportScope,
  connect,
}: {
  op: Extract<OpName, "request_traces.get" | "request_traces.get_instance">;
  input: Record<string, unknown>;
  id: string;
  /** `/org/project/env` for link chips and invocations; null on the instance pages (env-less requests) */
  base: string | null;
  listHref: string;
  userHref: ((userId: string) => string) | null;
  /** the env's ids for the Export menu (env pages only: env-less requests are not exported) */
  exportScope?: { org_id: string; project_id: string; env_id: string; canSend: boolean };
  /** "Connect Cloudflare" for the Edge section (env pages only) */
  connect?: ReactNode;
}) {
  const api = useApi();
  const [view, setView] = useUrlFilter("view");
  const q = useOpQuery<RequestTraceDetail>(
    op,
    { ...input, id },
    { retry: (n, e) => !notKept(e) && n < 2 },
  );
  // an id no kept request has may be an edge request id Ket never saw (edge only): its HTTP log
  const edgeOnly = useOpQuery<TraceEdge>(
    `${isRay(id) ? "cloudflare_edge" : "railway_edge"}.http_log${op === "request_traces.get" ? "" : "_instance"}`,
    { ...input, id },
    { enabled: notKept(q.error) && idKind(id) === "client", retry: false },
  );
  const [selected, setSelected] = useState<string | null>(null);
  const [open, setOpen] = useState<string | null>(null);
  const waterfallView = view === "waterfall";
  const d = q.data;
  const envId = typeof input.env_id === "string" ? input.env_id : undefined;
  const logs = !!d && hasLogs(d, envId);
  const logsView = view === "logs" && logs;
  // the flamegraph shows Ket's spans; the waterfall adds the edge (its spans, or bars from its HTTP log)
  const own = useMemo(() => (d ? ketSpans(d.spans) : []), [d]);
  const wf = useMemo(() => (d ? waterfallSpans(d) : { spans: [], offsetUs: 0 }), [d]);
  const shown = waterfallView ? wf.spans : own;
  // Ket's critical path in both views: the edge bars wrap it, they are not on it
  const critical = useMemo(() => criticalPath(own), [own]);
  const linked = useMemo(
    () => new Set(shown.filter((s) => spanLink(s, d?.links ?? [])).map((s) => s.span_id)),
    [shown, d],
  );
  const order = useMemo(() => {
    // tree order (the flamegraph's and the waterfall's j/k order)
    const kids = new Map<string | null, typeof shown>();
    for (const s of shown) kids.set(s.parent_span_id, [...(kids.get(s.parent_span_id) ?? []), s]);
    const ids = new Set(shown.map((s) => s.span_id));
    const out: typeof shown = [];
    const walk = (s: (typeof shown)[number]) => {
      out.push(s);
      for (const c of (kids.get(s.span_id) ?? []).sort((a, b) => a.start_us - b.start_us)) walk(c);
    };
    for (const r of shown.filter((s) => !s.parent_span_id || !ids.has(s.parent_span_id))) walk(r);
    return out;
  }, [shown]);

  if (q.isError) {
    if (notKept(q.error) && edgeOnly.data?.http_log)
      return <EdgeOnlyPage edge={edgeOnly.data} listHref={listHref} />;
    if (notKept(q.error) && edgeOnly.isFetching) return <PageSkeleton />;
    if (notKept(q.error))
      return (
        <Page>
          <EmptyState
            variant="no-results"
            title={t(isRay(id) ? "reqtrace.cf.ray_missing" : "reqtrace.missing")}
            description={isRay(id) ? t("reqtrace.cf.ray_missing_body") : undefined}
            action={
              <Button variant="outline" render={<Link to={listHref as "/"} />}>
                {t("reqtrace.all")}
              </Button>
            }
          />
        </Page>
      );
    return <QueryError error={q.error} retry={() => q.refetch()} />;
  }
  if (!d) return <PageSkeleton />;
  const tr = d.trace;
  const endUs = responseEnd(own, tr);
  const root = rootOf(own);
  const truncated = root?.attributes["ket.truncated"] === true;
  const followUp = d.invocations.filter((i) => i.follow_up);
  const at = open ? order.findIndex((s) => s.span_id === open) : -1;
  const openSpan = (sid: string) => {
    setSelected(sid);
    setOpen(sid);
  };

  const otel: Trace = {
    trace_id: tr.trace_id,
    start: tr.ts,
    duration_ms: tr.duration_us / 1000,
    span_count: tr.span_count,
    error_count: tr.error_count,
    services: ["ket"],
    spans: asOtelSpans(wf.spans, tr.ts),
    truncated: false,
    ai_requests: null,
    crashes: null,
  };
  const byId = new Map(shown.map((s) => [s.span_id, s]));
  const decor: WaterfallDecor = {
    legend: false,
    color: (s) => categoryFill(categoryOf(byId.get(s.span_id) ?? s), critical.has(s.span_id)),
    faded: (s) => !!byId.get(s.span_id)?.cached,
    hatched: (s) => byId.get(s.span_id)?.phase === "post_response",
    badges: (s) => {
      const r = byId.get(s.span_id);
      return (
        <>
          {r?.cached && (
            <span className="shrink-0 rounded-sm bg-muted px-1 text-micro text-muted-foreground">
              {t("reqtrace.cached")}
            </span>
          )}
          {r && spanEdge(r) === "cloudflare" && CLOUDFLARE_CHIP}
          {r && <NodeChip span={r} own={tr.node} />}
        </>
      );
    },
    marker: { ns: (endUs + wf.offsetUs) * 1000, label: t("reqtrace.response_sent") },
    onOpen: openSpan,
  };

  const copyTree = async () => {
    try {
      const r = await api.op<RequestTraceDetail>(op, { ...input, id, format: "tree" });
      await navigator.clipboard.writeText(r.tree ?? "");
      toast.success(t("reqtrace.tree_copied"));
    } catch (e) {
      toast.error(e);
    }
  };

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("reqtrace.title"), href: listHref },
          { label: tr.request_id.length > 14 ? `${tr.request_id.slice(0, 12)}…` : tr.request_id },
        ]}
        title={
          <span>
            <span className="text-muted-foreground">{tr.method}</span> {tr.op ?? tr.route}
          </span>
        }
        description={<CopyValue value={tr.request_id} label={t("reqtrace.request")} />}
        meta={
          <>
            <StatusBadge tone={statusTone(tr.status)} label={String(tr.status)} />
            <span className="tabular-nums">{fmtUs(tr.duration_us)}</span>
            <span>{keepLabel(tr.keep_reason)}</span>
            <Ago iso={tr.ts} />
          </>
        }
        actions={
          exportScope && (
            <RequestExportMenu
              scope={exportScope}
              id={tr.request_id}
              canSend={exportScope.canSend}
            />
          )
        }
        overflow={[
          {
            id: "copy-tree",
            label: t("reqtrace.copy_tree"),
            icon: <ClipboardCopy aria-hidden />,
            onSelect: copyTree,
          },
          copyAction("copy-id", t("menu.copy_id"), tr.request_id),
        ]}
      >
        <div className="pt-2">
          <LinkChips links={d.links} base={base} requestId={tr.request_id} />
        </div>
      </PageHeader>
      {(tr.partial || truncated) && (
        <Alert variant="info">
          <AlertDescription>
            {tr.partial ? t("reqtrace.partial") : t("reqtrace.truncated")}
          </AlertDescription>
        </Alert>
      )}
      <Panel className="px-4 py-3">
        <dl className="grid grid-cols-[repeat(auto-fill,minmax(9.5rem,1fr))] gap-x-6 gap-y-3">
          <Fact label={t("reqtrace.duration")}>
            <span className="tabular-nums">{fmtUs(tr.duration_us)}</span>
          </Fact>
          <Fact label={t("reqtrace.ttfb")}>
            <span className="tabular-nums">{fmtUs(tr.ttfb_us)}</span>
          </Fact>
          <Fact label={t("reqtrace.post")}>
            <span className="tabular-nums">{tr.post_us > 0 ? fmtUs(tr.post_us) : "—"}</span>
          </Fact>
          <Fact label={t("reqtrace.type")}>{tr.type}</Fact>
          <Fact label={t("reqtrace.source")}>{t(`reqtrace.source.${tr.source ?? "other"}`)}</Fact>
          {tr.op && tr.op !== tr.route && (
            <Fact label={t("reqtrace.route")}>
              <span title={tr.route}>{tr.route}</span>
            </Fact>
          )}
          <Fact label={t("reqtrace.user")}>
            {tr.user_id ? (
              userHref ? (
                <Link
                  to={userHref(tr.user_id) as "/"}
                  className="font-mono text-mono underline-offset-2 hover:underline"
                >
                  {tr.user_id}
                </Link>
              ) : (
                <span className="font-mono text-mono">{tr.user_id}</span>
              )
            ) : (
              dash
            )}
          </Fact>
          <Fact label={t("reqtrace.key")}>
            {tr.key_id ? <span className="font-mono text-mono">{tr.key_id}</span> : dash}
          </Fact>
          <Fact label={t("reqtrace.model")}>
            {tr.model ? (
              <span title={[tr.model, tr.provider].filter(Boolean).join(" · ")}>
                {tr.model}
                {tr.provider && <span className="text-muted-foreground"> · {tr.provider}</span>}
              </span>
            ) : (
              dash
            )}
          </Fact>
          <Fact label={t("reqtrace.node")}>{tr.node || dash}</Fact>
          <Fact label={t("reqtrace.keep_reason")}>{keepLabel(tr.keep_reason)}</Fact>
          <Fact label={t("reqtrace.spans")}>
            <span className="tabular-nums">
              {formatNumber(tr.span_count)}
              {tr.error_count > 0 && (
                <span className="text-destructive-foreground">
                  {" "}
                  ·{" "}
                  {t(tr.error_count === 1 ? "otel.n_errors_one" : "otel.n_errors", {
                    n: formatNumber(tr.error_count),
                  })}
                </span>
              )}
            </span>
          </Fact>
          {tr.error_code && (
            <Fact label={t("reqtrace.error_code")}>
              <span className="font-mono text-destructive-foreground text-mono">
                {tr.error_code}
              </span>
            </Fact>
          )}
          {tr.client_request_id && (
            <Fact label={t("reqtrace.client_id")}>
              <span className="font-mono text-mono" title={tr.client_request_id}>
                {tr.client_request_id}
              </span>
            </Fact>
          )}
          {tr.country && (
            <Fact label={t("reqtrace.location")}>
              {[tr.city, tr.region, tr.country].filter(Boolean).join(", ")}
            </Fact>
          )}
          {tr.cache_hits.length > 0 && (
            <Fact label={t("reqtrace.cache_hits")}>
              <span title={tr.cache_hits.join(", ")}>{tr.cache_hits.join(", ")}</span>
            </Fact>
          )}
          {d.customer_parent && (
            <Fact label={t("reqtrace.called_from")} className="col-span-2">
              <CalledFrom
                parent={d.customer_parent}
                href={base && `${base}/traces/${tr.trace_id}`}
              />
            </Fact>
          )}
        </dl>
      </Panel>
      {tr.edge_kind && <EdgeSection trace={tr} edge={d.edge} connect={connect} />}
      <section className="flex min-w-0 flex-col gap-3" aria-label={t("reqtrace.spans")}>
        <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
          <SegmentedControl role="group" aria-label={t("reqtrace.view")}>
            {(["flame", "waterfall", ...(logs ? (["logs"] as const) : [])] as const).map((v) => {
              const on = (logsView ? "logs" : waterfallView ? "waterfall" : "flame") === v;
              return (
                <SegmentedControlItem
                  key={v}
                  aria-pressed={on}
                  data-pressed={on ? "" : undefined}
                  onClick={() => setView(v === "flame" ? undefined : v)}
                >
                  {v === "flame"
                    ? t("reqtrace.flamegraph")
                    : v === "logs"
                      ? t("reqtrace.logs")
                      : t("otel.waterfall")}
                </SegmentedControlItem>
              );
            })}
          </SegmentedControl>
          {!logsView && <Legend spans={shown} />}
        </div>
        {logsView ? (
          <RequestLogs d={d} envId={envId} />
        ) : waterfallView ? (
          <Waterfall trace={otel} decor={decor} />
        ) : (
          <Flamegraph
            spans={own}
            critical={critical}
            responseEndUs={endUs}
            selected={selected}
            onSelect={setSelected}
            onOpen={openSpan}
            linked={linked}
          />
        )}
      </section>
      {followUp.length > 0 && (
        <Section title={t("reqtrace.follow_up")}>
          <FollowUp items={followUp} base={base} />
        </Section>
      )}
      <RequestSpanDrawer
        span={open ? byId.get(open) : undefined}
        detail={{ ...d, spans: shown }}
        base={base}
        onClose={() => setOpen(null)}
        onPrev={at > 0 ? () => openSpan(order[at - 1].span_id) : undefined}
        onNext={
          at >= 0 && at < order.length - 1 ? () => openSpan(order[at + 1].span_id) : undefined
        }
      />
    </Page>
  );
}

/** The replica and region of a span that ran on another node (a shard owner call); nothing for the own node. */
function NodeChip({ span, own }: { span: ReqSpan; own: string | null | undefined }) {
  const at = remoteNode(span, own);
  if (!at) return null;
  const label = at.region
    ? [regionName(at.region), at.replica?.slice(0, 8)].filter(Boolean).join(" · ")
    : at.node;
  return (
    <span
      title={t("reqtrace.ran_on", {
        node: [at.node, at.replica, at.region].filter(Boolean).join(" · "),
      })}
      className="min-w-0 max-w-48 shrink truncate rounded-sm bg-muted px-1 text-micro text-muted-foreground"
    >
      {label}
    </span>
  );
}
