// Request analysis building blocks (13 §19): the kept-requests grid, link chips (only the links the API resolved for
// the viewer), the id box, the span drawer, and `RequestTraceLink`: the "Request trace" button the handler views
// (AI request, script invocation, crash, webhook delivery, agent run) show when their request was kept.
import { Link, useNavigate, useRouteContext } from "@tanstack/react-router";
import {
  Activity,
  Bot,
  Bug,
  Cloud,
  FileCode2,
  Flag,
  Hourglass,
  Link2,
  type LucideIcon,
  Route,
  Search,
  Send,
  Sparkles,
  Waypoints,
  Webhook,
} from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Ago } from "@/components/ai-obs/parts";
import { type Column, DataGrid, type GridPaging } from "@/components/data-grid";
import { AttributeList, AttributesSection } from "@/components/otel/attributes";
import { FactsList } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  fmtUs,
  idKind,
  linkHref,
  normalizeId,
  type ReqSpan,
  type RequestTrace,
  type RequestTraceDetail,
  selfTime,
  shortRailwayId,
  spanLabel,
  spanLink,
  statusTone,
  type TraceInvocation,
  type TraceLink,
} from "@/lib/requests";
import { can, type MeProject } from "@/lib/session";
import { cn } from "@/lib/utils";

const KIND_ICON: Record<string, LucideIcon> = {
  ai_request: Bot,
  script_invocation: FileCode2,
  agent_run: Sparkles,
  crash: Bug,
  webhook_delivery: Webhook,
  flag_explain: Flag,
  job: Hourglass,
  event_batch: Activity,
  journey_enrollment: Route,
  message_delivery: Send,
  customer_trace: Waypoints,
  cloudflare_ray: Cloud,
};

export const kindLabel = (kind: string) =>
  (t(`reqtrace.link.${kind}` as MessageKey) as string | undefined) ?? kind.replace(/_/g, " ");

const shortId = (id: string) => (id.length > 18 ? `${id.slice(0, 14)}…` : id);

/** One resolved link as a chip: icon, kind, short id; a link when the API gave a path. */
export function LinkChip({
  link,
  base,
  requestId,
}: {
  link: TraceLink;
  base: string | null;
  requestId: string;
}) {
  const Icon = KIND_ICON[link.kind] ?? Link2;
  const href = base ? linkHref(link, base, requestId) : null;
  const body = (
    <>
      <Icon aria-hidden />
      <span>{kindLabel(link.kind)}</span>
      <span className="font-mono text-mono text-muted-foreground">{shortId(link.id)}</span>
    </>
  );
  if (!href)
    return (
      <span
        data-link-kind={link.kind}
        className="inline-flex h-7 items-center gap-1.5 rounded-lg border px-2.5 text-body [&_svg]:size-4 [&_svg]:text-muted-foreground"
      >
        {body}
      </span>
    );
  return (
    <Button
      variant="outline"
      size="sm"
      data-link-kind={link.kind}
      title={link.id}
      render={<Link to={href as "/"} />}
    >
      {body}
    </Button>
  );
}

/** The header's chips: one per resolved link (several of a kind group under one chip with a count). */
export function LinkChips({
  links,
  base,
  requestId,
}: {
  links: TraceLink[];
  base: string | null;
  requestId: string;
}) {
  if (links.length === 0) return null;
  return (
    // biome-ignore lint/a11y/useSemanticElements: a group of links, not form controls (no <fieldset>)
    <div
      role="group"
      className="flex flex-wrap items-center gap-2"
      aria-label={t("reqtrace.linked")}
    >
      {links.map((l) => (
        <LinkChip key={`${l.kind}:${l.id}`} link={l} base={base} requestId={requestId} />
      ))}
    </div>
  );
}

/** One fact of a request's facts grid (`<dl>`): label over value, both truncated. */
export function Fact({
  label,
  children,
  className,
}: {
  label: string;
  children: ReactNode;
  className?: string;
}) {
  return (
    <div className={cn("flex min-w-0 flex-col gap-0.5", className)} data-copy-row>
      <dt className="truncate text-meta text-muted-foreground">{label}</dt>
      <dd className="min-w-0 truncate text-body">{children ?? "—"}</dd>
    </div>
  );
}

const typeChip = (type: string) => (
  <span className="inline-flex h-5 shrink-0 items-center rounded-sm bg-muted px-1.5 font-medium text-micro text-muted-foreground">
    {type}
  </span>
);

/** Cloudflare's ray id of a row, hidden by default (28 §14). */
export const rayColumn = <R,>(ray: (r: R) => string | null | undefined): Column<R> => ({
  id: "ray",
  header: t("reqtrace.cf.ray"),
  className: "w-48",
  defaultHidden: true,
  title: (r) => ray(r) ?? undefined,
  cell: (r) =>
    ray(r) ? (
      <span className="truncate font-mono text-mono">{ray(r)}</span>
    ) : (
      <span className="text-muted-foreground">—</span>
    ),
});

const rayOf = (r: RequestTrace) => (r.edge_kind === "cloudflare" ? r.edge_request_id : null);

/** The kept requests of a list Op page set; a row opens `hrefOf(row)`. */
export function RequestsGrid({
  id,
  rows,
  loading,
  paging,
  empty,
  toolbar,
  hrefOf,
  userHref,
}: {
  id: string;
  rows: RequestTrace[] | undefined;
  loading: boolean;
  paging?: GridPaging;
  empty: ReactNode;
  toolbar?: ReactNode;
  hrefOf: (r: RequestTrace) => string;
  /** a user's page (env lists); null on the instance list */
  userHref: ((userId: string) => string) | null;
}) {
  const navigate = useNavigate();
  const max = Math.max(1, ...(rows ?? []).map((r) => r.duration_us));
  const columns: Column<RequestTrace>[] = [
    {
      id: "request",
      header: t("reqtrace.request"),
      // the route is the main column; the req_ id lives in the tooltip and on the detail page
      className: "min-w-56 lg:min-w-70",
      title: (r) => `${r.method} ${r.route} · ${r.request_id}`,
      cell: (r) => (
        <span className="flex min-w-0 items-center gap-2">
          {typeChip(r.type)}
          <span className="truncate">
            <span className="text-muted-foreground">{r.method}</span> {r.route}
          </span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("reqtrace.status"),
      className: "w-24",
      cell: (r) => <StatusBadge tone={statusTone(r.status)} label={String(r.status)} />,
    },
    {
      id: "duration",
      header: t("reqtrace.duration"),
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
                r.error_count > 0 || r.status >= 500 ? "bg-destructive" : "bg-gray-700",
              )}
              style={{ width: `${Math.max(2, (r.duration_us / max) * 100)}%` }}
            />
          </span>
          {fmtUs(r.duration_us)}
        </span>
      ),
    },
    {
      id: "ttfb",
      header: t("reqtrace.ttfb"),
      numeric: true,
      // TTFB, Model and Kept-because only where the table has room (no clipped columns at 1024/1280)
      className: "hidden w-24 2xl:table-cell",
      cell: (r) => fmtUs(r.ttfb_us),
    },
    {
      id: "model",
      header: t("reqtrace.model"),
      className: "hidden w-36 2xl:table-cell",
      title: (r) => r.model ?? undefined,
      cell: (r) =>
        r.model ? (
          <span className="truncate">{r.model}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "user",
      header: t("reqtrace.user"),
      className: "w-36",
      title: (r) => r.user_id ?? undefined,
      cell: (r) =>
        r.user_id && userHref ? (
          <Link
            to={userHref(r.user_id) as "/"}
            className="truncate font-mono text-mono underline-offset-2 hover:underline"
            onClick={(e) => e.stopPropagation()}
          >
            {r.user_id}
          </Link>
        ) : r.user_id ? (
          <span className="truncate font-mono text-mono">{r.user_id}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "error",
      header: t("reqtrace.error_code"),
      // the status badge already flags failures; the code needs the room of a 1280 layout
      className: "hidden w-32 xl:table-cell",
      title: (r) => r.error_code ?? undefined,
      cell: (r) =>
        r.error_code ? (
          <span className="truncate font-mono text-destructive-foreground text-mono">
            {r.error_code}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "keep",
      header: t("reqtrace.keep_reason"),
      className: "hidden w-28 2xl:table-cell",
      cell: (r) => <span className="text-muted-foreground">{keepLabel(r.keep_reason)}</span>,
    },
    {
      id: "replica",
      header: t("reqtrace.edge.replica"),
      className: "w-36",
      defaultHidden: true,
      title: (r) =>
        r.replica_id ? [r.replica_id, r.replica_region].filter(Boolean).join(" · ") : undefined,
      cell: (r) =>
        r.replica_id ? (
          <span className="flex min-w-0 items-center gap-1.5">
            <span className="font-mono text-mono">{shortRailwayId(r.replica_id)}</span>
            {r.replica_region && (
              <span className="truncate text-muted-foreground">{r.replica_region}</span>
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "edge_region",
      header: t("reqtrace.edge.region"),
      className: "w-32",
      defaultHidden: true,
      title: (r) => r.edge_region ?? undefined,
      cell: (r) =>
        r.edge_region ? (
          <span className="truncate">{r.edge_region}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    rayColumn(rayOf),
    {
      id: "spans",
      header: t("reqtrace.spans"),
      numeric: true,
      className: "w-20",
      defaultHidden: true,
      cell: (r) => formatNumber(r.span_count),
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
      id={id}
      label={t("reqtrace.title")}
      columns={columns}
      rows={rows}
      rowKey={(r) => r.request_id}
      loading={loading}
      onOpen={(r) => void navigate({ to: hrefOf(r) as "/" })}
      rowActions={(r) => {
        const ray = rayOf(r);
        return [
          copyAction("copy-trace", t("reqtrace.copy_trace"), r.trace_id),
          !!ray && copyAction("copy-ray", t("reqtrace.cf.copy_ray"), ray),
        ];
      }}
      toolbar={toolbar}
      empty={empty}
      paging={paging}
    />
  );
}

export const keepLabel = (reason: string) =>
  (t(`reqtrace.keep.${reason}` as MessageKey) as string | undefined) ?? reason;

/**
 * The id box: a pasted `req_…`, `air_…`, 32-hex trace id, ray id or client x-request-id opens that request (`open`); an id it
 * cannot read says so instead of navigating.
 */
export function IdLookup({ open }: { open: (id: string) => void }) {
  const [v, setV] = useState("");
  const [bad, setBad] = useState(false);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!idKind(v)) {
      setBad(v.trim() !== "");
      return;
    }
    open(normalizeId(v));
  };
  return (
    <form onSubmit={submit} className="relative">
      <Search
        aria-hidden
        className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 text-muted-foreground"
      />
      <Input
        size="sm"
        value={v}
        onChange={(e) => {
          setV(e.target.value);
          setBad(false);
        }}
        aria-invalid={bad || undefined}
        placeholder={t("reqtrace.id_placeholder")}
        aria-label={t("reqtrace.open_id")}
        title={bad ? t("reqtrace.id_invalid") : undefined}
        className="w-72 ps-6 font-mono"
      />
    </form>
  );
}

/** clock differences between a trace's exporter and Ket */
const LOOKUP_MS = 5 * 60_000;

/**
 * "Request trace" for a handler view (13 §15.5 reverse links): looks the request up once (`request_traces.get` in
 * its compact tree form) and shows a link only when a kept trace exists and the viewer may read analytics. Reads the
 * env from the route context, so it renders nothing outside an environment. A trace id (32 hex) is looked up `around`
 * the trace, since only `req_` and `air_` ids say when they were made.
 */
export function RequestTraceLink({
  requestId,
  around,
  variant = "outline",
}: {
  requestId: string | null | undefined;
  around?: { from: string; ms: number };
  variant?: "outline" | "ghost";
}) {
  const ctx = useRouteContext({ strict: false }) as {
    org?: { slug: string };
    project?: MeProject;
    env?: { id: string; slug: string };
  };
  const id = requestId && (/^(req|air)_/.test(requestId) || around) ? requestId : null;
  const allowed = !!ctx.project && !!ctx.env && can(ctx.project, "analytics:read");
  const q = useOpQuery<RequestTraceDetail>(
    "request_traces.get",
    {
      env_id: ctx.env?.id ?? "",
      id: id ?? "",
      format: "tree",
      ...(around && {
        from: new Date(Date.parse(around.from) - LOOKUP_MS).toISOString(),
        to: new Date(Date.parse(around.from) + around.ms + LOOKUP_MS).toISOString(),
      }),
    },
    { enabled: !!id && allowed, retry: false, staleTime: 60_000, refetchOnWindowFocus: false },
  );
  if (!id || !allowed || !q.data || !ctx.org || !ctx.project || !ctx.env) return null;
  const base = `/${ctx.org.slug}/${ctx.project.slug}/${ctx.env.slug}`;
  return (
    <Button
      variant={variant}
      size="sm"
      render={<Link to={`${base}/requests/${q.data.trace.request_id}` as "/"} />}
    >
      <Waypoints aria-hidden />
      {t("reqtrace.trace_link")}
    </Button>
  );
}

/** True when a `request_traces.get` failed because the request is not kept (or expired). */
export const notKept = (e: unknown) => e instanceof ApiError && e.status === 404;

/** The span drawer: timing, the resolved link, attributes (masked values stay masked), events and OTel links. */
export function RequestSpanDrawer({
  span,
  detail,
  base,
  onClose,
  onPrev,
  onNext,
}: {
  span: ReqSpan | undefined;
  detail: RequestTraceDetail;
  base: string | null;
  onClose: () => void;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const parent = span?.parent_span_id
    ? detail.spans.find((s) => s.span_id === span.parent_span_id)
    : undefined;
  // a trace context Cloudflare's zone or the caller sent, whose own span never arrived (28 §13.2)
  const parentLabel = parent
    ? spanLabel(parent)
    : span?.parent_span_id && detail.trace.edge_kind === "cloudflare" && !detail.customer_parent
      ? t("reqtrace.cf.parent_missing")
      : "—";
  const link = span ? spanLink(span, detail.links) : undefined;
  const followUp: TraceInvocation[] =
    span && !span.parent_span_id ? detail.invocations.filter((i) => i.follow_up) : [];
  const attrs = span
    ? Object.fromEntries(
        Object.entries(span.attributes).filter(([k]) => !k.startsWith("ket.link.")),
      )
    : {};
  return (
    <Sheet open={!!span} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" size="md">
        {span && (
          <>
            <SheetHeader onPrev={onPrev} onNext={onNext}>
              <SheetTitle className="flex min-w-0 items-center gap-2">
                <span className="truncate">{spanLabel(span)}</span>
                {span.status === "error" && <StatusBadge status="error" />}
              </SheetTitle>
              <SheetDescription className="text-meta">
                {fmtUs(span.duration_us)} · +{fmtUs(span.start_us)}
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6 overflow-y-auto">
              {span.status_message && (
                <p className="whitespace-pre-wrap break-words rounded-xl border bg-muted/40 p-3 font-mono text-mono">
                  {span.status_message}
                </p>
              )}
              <FactsList
                facts={[
                  { label: t("reqtrace.starts_at"), value: `+${fmtUs(span.start_us)}` },
                  { label: t("reqtrace.duration"), value: fmtUs(span.duration_us) },
                  { label: t("reqtrace.self_time"), value: fmtUs(selfTime(span, detail.spans)) },
                  ...(span.aggregate
                    ? [
                        {
                          label: t("reqtrace.aggregate"),
                          value: t("reqtrace.aggregate_value", {
                            n: formatNumber(span.aggregate.count),
                            max: fmtUs(span.aggregate.max_us),
                          }),
                        },
                      ]
                    : []),
                  { label: t("otel.kind"), value: span.kind },
                  {
                    label: t("reqtrace.phase"),
                    value:
                      span.phase === "post_response"
                        ? t("reqtrace.after_response")
                        : t("reqtrace.before_response"),
                  },
                  ...(span.cached
                    ? [{ label: t("reqtrace.cache"), value: t("reqtrace.cached") }]
                    : []),
                  { label: t("otel.parent"), value: parentLabel },
                  { label: t("otel.span_id"), value: span.span_id, mono: true },
                ]}
              />
              {link && (
                <div className="flex flex-wrap gap-2">
                  <LinkChip link={link} base={base} requestId={detail.trace.request_id} />
                </div>
              )}
              {Object.keys(attrs).length > 0 && (
                <AttributesSection title={t("otel.attributes")} attributes={attrs} />
              )}
              {span.events.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-meta text-muted-foreground">{t("otel.events")}</h3>
                  <ul className="flex flex-col gap-3">
                    {span.events.map((ev, i) => (
                      // biome-ignore lint/suspicious/noArrayIndexKey: events are positional
                      <li key={i} className="flex flex-col gap-1.5">
                        <span className="flex items-baseline justify-between gap-3 text-body">
                          <span className="truncate font-medium">{ev.name}</span>
                          <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
                            +{fmtUs(ev.offset_us)}
                          </span>
                        </span>
                        {Object.keys(ev.attributes).length > 0 && (
                          <AttributeList attributes={ev.attributes} label={ev.name} />
                        )}
                      </li>
                    ))}
                  </ul>
                </section>
              )}
              {span.links.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-meta text-muted-foreground">{t("otel.links")}</h3>
                  <JsonInspector value={span.links} label={t("otel.links")} />
                </section>
              )}
              {followUp.length > 0 && (
                <section className="flex flex-col gap-2">
                  <h3 className="text-meta text-muted-foreground">{t("reqtrace.follow_up")}</h3>
                  <FollowUp items={followUp} base={base} />
                </section>
              )}
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

/** Script invocations that ran after the request (`.background` hooks, durable jobs), with their status. */
export function FollowUp({ items, base }: { items: TraceInvocation[]; base: string | null }) {
  return (
    <div data-slot="list" className="flex flex-col">
      {items.map((i) => {
        const row = (
          <div
            key={i.inv_id}
            className="flex min-h-10 min-w-0 items-center gap-3 rounded-xl px-3 py-1.5 hover:bg-muted"
          >
            <FileCode2 aria-hidden className="size-4 shrink-0 text-muted-foreground" />
            <span className="min-w-0 flex-1 truncate font-mono text-mono">{i.hook}</span>
            <StatusBadge status={i.status} />
            <span className="w-16 shrink-0 text-end text-meta text-muted-foreground tabular-nums">
              {fmtUs(i.wall_us)}
            </span>
            <Ago iso={i.ts} className="w-24 shrink-0 text-end text-meta text-muted-foreground" />
          </div>
        );
        return base ? (
          <Link
            key={i.inv_id}
            to={`${base}/scripts/${i.script_id}/invocations?inv=${i.inv_id}` as "/"}
            className="rounded-xl outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset"
          >
            {row}
          </Link>
        ) : (
          <div key={i.inv_id}>{row}</div>
        );
      })}
    </div>
  );
}
