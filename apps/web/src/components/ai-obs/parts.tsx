// Building blocks of the AI observability pages (OXU-344 part 2): relative times, the facts sidebar, a mono code
// block with line numbers, a progress meter, the request quick-look drawer and the request summary sections that
// the drawer and the request page share.
import { Link } from "@tanstack/react-router";
import { Check, Copy, ExternalLink } from "lucide-react";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { type Range, rangeBounds, useRange } from "@/components/filter-bar";
import { Panel } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { JsonInspector, parseJsonish } from "@/components/ui/json-inspector";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Tip } from "@/components/ui/tooltip";
import {
  type AiRequest,
  type Conversation,
  fmtCost,
  fmtCostExact,
  fmtMs,
  requestStatus,
  tokensOf,
} from "@/lib/ai-obs";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

const nowMinute = () => Math.floor(Date.now() / 60_000) * 60_000;

/** The URL range's bounds, rounded to the minute so query keys stay put, moving with the clock. */
export function useBounds(fallback: Range = "7d") {
  const [range] = useRange(fallback);
  const [minute, setMinute] = useState(nowMinute);
  useEffect(() => {
    const id = setInterval(() => setMinute(nowMinute()), 60_000);
    return () => clearInterval(id);
  }, []);
  return { range, ...useMemo(() => rangeBounds(range, minute), [range, minute]) };
}

/** The base path of the AI pages in the current env. */
export const aiBase = (org: { slug: string }, project: { slug: string }, env: { slug: string }) =>
  `/${org.slug}/${project.slug}/${env.slug}/ai`;

/** A link to a built path that may carry a query (`/…/requests?key_id=k`): the query becomes the route search. */
export function QLink({
  href,
  className,
  title,
  children,
}: {
  href: string;
  className?: string;
  title?: string;
  children: ReactNode;
}) {
  const [path, query = ""] = href.split("?");
  return (
    <Link
      to={path as "/"}
      search={Object.fromEntries(new URLSearchParams(query)) as never}
      className={className}
      title={title}
    >
      {children}
    </Link>
  );
}

/** "3 minutes ago" with the absolute time on hover (DESIGN.md checklist 24). */
export function Ago({ iso, className }: { iso: string | null | undefined; className?: string }) {
  if (!iso) return <span className="text-muted-foreground">—</span>;
  return (
    <time dateTime={iso} title={formatDateTime(iso)} className={cn("whitespace-nowrap", className)}>
      {formatAgo(iso)}
    </time>
  );
}

/** A mono id that truncates, with the full value on hover and a copy button (`copy={false}` for display-only text). */
export function Mono({
  children,
  className,
  copy = true,
}: {
  children: ReactNode;
  className?: string;
  copy?: boolean;
}) {
  if (copy && typeof children === "string")
    return <CopyValue value={children} className={className} />;
  return (
    <span
      className={cn("truncate font-mono text-mono", className)}
      title={typeof children === "string" ? children : undefined}
    >
      {children}
    </span>
  );
}

export type Fact = [label: string, value: ReactNode];

/** The facts list of a detail page's sidebar or a drawer: label left, value right, hairline rows. */
export function Facts({ items, className }: { items: Fact[]; className?: string }) {
  return (
    <dl className={cn("flex flex-col divide-y", className)}>
      {items.map(([label, value]) => (
        <div
          key={label}
          className="flex min-w-0 items-center justify-between gap-4 py-2"
          data-copy-row
        >
          <dt className="shrink-0 text-meta text-muted-foreground">{label}</dt>
          <dd className="flex min-w-0 items-center justify-end gap-1 text-end text-body tabular-nums">
            {value ?? <span className="text-muted-foreground">—</span>}
          </dd>
        </div>
      ))}
    </dl>
  );
}

/** A titled panel of facts (the sidebar of entity pages, 320 px). */
export function FactsPanel({
  title,
  items,
  children,
}: {
  title: string;
  items?: Fact[];
  children?: ReactNode;
}) {
  return (
    <Panel className="flex flex-col gap-1 p-4">
      <h2 className="text-section">{title}</h2>
      {items && <Facts items={items} />}
      {children}
    </Panel>
  );
}

/** A detail page body: main column and the 320 px facts sidebar (stacked below `lg`). */
export function DetailLayout({ main, side }: { main: ReactNode; side: ReactNode }) {
  return (
    <div className="grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
      <div className="flex min-w-0 flex-col gap-6">{main}</div>
      <aside className="flex min-w-0 flex-col gap-4">{side}</aside>
    </div>
  );
}

/** JSON (or text) in mono 12 with line numbers and a copy button (DESIGN.md "Code and logs"). */
export function CodeBlock({
  value,
  label,
  maxHeight = "28rem",
}: {
  value: unknown;
  label: string;
  maxHeight?: string;
}) {
  const [copied, setCopied] = useState(false);
  // request and response bodies are JSON (stored as text or as a value): a tree; other text stays text
  const json = useMemo(() => parseJsonish(value), [value]);
  if (json !== null && typeof json === "object")
    return <JsonInspector value={json} label={label} expandDepth={2} maxHeight={maxHeight} />;
  const text = typeof value === "string" ? value : JSON.stringify(value, null, 2);
  const lines = (text ?? "").split("\n");
  return (
    <div className="relative min-w-0 rounded-xl border bg-muted/50">
      <Button
        size="icon-xs"
        variant="ghost"
        className="absolute end-2 top-2 z-10"
        aria-label={t("aio.copy", { what: label })}
        title={t("aio.copy", { what: label })}
        onClick={() =>
          void navigator.clipboard
            ?.writeText(text ?? "")
            .then(() => {
              setCopied(true);
              setTimeout(() => setCopied(false), 1500);
            })
            .catch(() => {})
        }
      >
        {copied ? <Check aria-hidden /> : <Copy aria-hidden />}
      </Button>
      <section
        aria-label={label}
        className="overflow-auto py-3"
        style={{ maxHeight }}
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be reachable by keyboard
        tabIndex={0}
      >
        <pre className="font-mono text-mono">
          <code className="grid grid-cols-[auto_1fr]">
            {lines.map((l, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: lines are positional
              <span key={i} className="contents">
                <span
                  aria-hidden
                  className="select-none pe-3 ps-3 text-end text-muted-foreground/70"
                >
                  {i + 1}
                </span>
                <span className="whitespace-pre-wrap pe-10 [overflow-wrap:anywhere]">{l}</span>
              </span>
            ))}
          </code>
        </pre>
      </section>
    </div>
  );
}

/** A thin progress bar with its numbers (eval runs, batches, video jobs). */
export function Meter({
  value,
  total,
  label,
  tone = "brand",
  className,
}: {
  value: number;
  total: number;
  label?: string;
  tone?: "brand" | "error";
  className?: string;
}) {
  const pct = total > 0 ? Math.min(100, (value / total) * 100) : 0;
  return (
    <span className={cn("flex min-w-0 items-center gap-2", className)}>
      <span
        role="progressbar"
        aria-valuemin={0}
        aria-valuemax={total}
        aria-valuenow={value}
        aria-label={label}
        className="h-1.5 min-w-12 flex-1 overflow-hidden rounded-full bg-muted"
      >
        <span
          className={cn(
            "block h-full rounded-full",
            tone === "error" ? "bg-destructive" : "bg-brand",
          )}
          style={{ width: `${pct}%` }}
        />
      </span>
      <span className="shrink-0 text-meta text-muted-foreground tabular-nums">
        {formatNumber(value)}/{formatNumber(total)}
      </span>
    </span>
  );
}

/** A share bar for a ranked list (spend by group). */
export function ShareBar({ share, className }: { share: number; className?: string }) {
  return (
    <span
      aria-hidden
      className={cn("block h-1.5 w-full overflow-hidden rounded-full bg-muted", className)}
    >
      <span
        className="block h-full rounded-full bg-chart-1"
        style={{ width: `${Math.max(0, Math.min(1, share)) * 100}%` }}
      />
    </span>
  );
}

export const Cost = ({ micros }: { micros: number | null | undefined }) => (
  <span title={fmtCostExact(micros)}>{fmtCost(micros)}</span>
);

// --- request summary -------------------------------------------------------------------------------------------

/** Where the request went: requested model → alias → provider / upstream model. */
export function RouteLine({ r }: { r: AiRequest }) {
  return (
    <span className="flex min-w-0 flex-wrap items-center gap-1.5 text-body">
      <Mono>{r.requested_model ?? "?"}</Mono>
      <span aria-hidden className="text-muted-foreground">
        →
      </span>
      {r.provider_slug && <span className="text-muted-foreground">{r.provider_slug} /</span>}
      <Mono>{r.upstream_model ?? "?"}</Mono>
    </span>
  );
}

/** The timing split of a request: Ket overhead, time to first token and the rest, as one stacked bar. */
export function TimingBar({ r }: { r: AiRequest }) {
  const total = r.latency_ms ?? 0;
  const overhead = (r.ket_overhead_us ?? 0) / 1000;
  const ttft = r.ttft_ms ?? 0;
  if (!total) return <p className="text-meta text-muted-foreground">{t("aio.no_timing")}</p>;
  const seg = (ms: number) => `${Math.max(0, Math.min(100, (ms / total) * 100))}%`;
  return (
    <div className="flex flex-col gap-2">
      <div className="flex h-2 w-full overflow-hidden rounded-full bg-muted" aria-hidden>
        <span className="h-full bg-chart-3" style={{ width: seg(overhead) }} />
        <span className="h-full bg-chart-1" style={{ width: seg(Math.max(0, ttft - overhead)) }} />
        <span className="h-full bg-chart-2" style={{ width: seg(Math.max(0, total - ttft)) }} />
      </div>
      <dl className="flex flex-wrap gap-x-5 gap-y-1 text-meta">
        {(
          [
            ["bg-chart-3", t("aio.overhead"), fmtMs(overhead)],
            ["bg-chart-1", t("aio.ttft"), r.ttft_ms != null ? fmtMs(r.ttft_ms) : "–"],
            ["bg-chart-2", t("aio.latency"), fmtMs(total)],
          ] as const
        ).map(([dot, label, value]) => (
          <div key={label} className="flex items-center gap-1.5">
            <span aria-hidden className={cn("size-2 rounded-full", dot)} />
            <dt className="text-muted-foreground">{label}</dt>
            <dd className="font-medium tabular-nums">{value}</dd>
          </div>
        ))}
      </dl>
    </div>
  );
}

/** Token and cost breakdown rows of a request. */
export function usageRows(r: AiRequest): [string, string, string?][] {
  const u = r.usage ?? {};
  const rows: [string, number | undefined][] = [
    [t("aio.tok_input"), u.input],
    [t("aio.tok_output"), u.output],
    [t("aio.tok_reasoning"), u.reasoning],
    [t("aio.tok_cache_read"), u.cache_read],
    [t("aio.tok_cache_write_5m"), u.cache_write_5m],
    [t("aio.tok_cache_write_1h"), u.cache_write_1h],
  ];
  const out: [string, string, string?][] = rows
    .filter(([, v], i) => i < 2 || (v ?? 0) > 0)
    .map(([l, v]) => [l, formatNumber(v ?? 0)]);
  if (u.audio_seconds_in) out.push([t("aio.audio_in"), `${u.audio_seconds_in} s`]);
  if (u.audio_seconds_out) out.push([t("aio.audio_out"), `${u.audio_seconds_out} s`]);
  return out;
}

export function UsageTable({ r }: { r: AiRequest }) {
  const costs: [string, number | null | undefined][] = [
    [t("aio.cost_billed"), r.cost_micros],
    [t("aio.cost_provider"), r.provider_cost_micros],
    [t("aio.cost_upstream"), r.upstream_cost_micros],
  ];
  return (
    <div className="grid min-w-0 gap-6 sm:grid-cols-2">
      <div className="flex min-w-0 flex-col gap-1">
        <h3 className="flex items-center gap-2 text-meta text-muted-foreground">
          {t("aio.tokens")}
          {r.usage_estimated && <StatusBadge tone="warning" label={t("aio.estimated")} />}
        </h3>
        <Facts items={usageRows(r).map(([l, v]) => [l, v])} />
      </div>
      <div className="flex min-w-0 flex-col gap-1">
        <h3 className="text-meta text-muted-foreground">{t("aio.cost")}</h3>
        <Facts
          items={[
            ...costs
              .filter(([, v], i) => i === 0 || v != null)
              .map(([l, v]): Fact => [l, <Cost key={l} micros={v} />]),
            ...(r.insured ? [[t("aio.insured"), t("aio.yes")] as Fact] : []),
          ]}
        />
      </div>
    </div>
  );
}

/** Quick look at a request (row click in a log): status, route, timing, usage, then a link to the full page. */
export function RequestDrawer({
  request,
  href,
  onClose,
}: {
  request: AiRequest | null;
  href: (id: string) => string;
  onClose: () => void;
}) {
  const r = request;
  return (
    <Sheet open={!!r} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" className="[--sheet-w:32rem]">
        {r && (
          <>
            <SheetHeader>
              <SheetTitle className="flex min-w-0 items-center gap-2">
                <span className="truncate">{r.requested_model ?? r.id}</span>
                <StatusBadge status={requestStatus(r)} />
              </SheetTitle>
              <SheetDescription className="flex flex-wrap items-center gap-x-3 text-meta">
                <Ago iso={r.ts} />
                <Mono>{r.id}</Mono>
              </SheetDescription>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6 overflow-y-auto">
              <section className="flex flex-col gap-2">
                <h3 className="text-meta text-muted-foreground">{t("aio.route")}</h3>
                <RouteLine r={r} />
              </section>
              <section className="flex flex-col gap-2">
                <h3 className="text-meta text-muted-foreground">{t("aio.timing")}</h3>
                <TimingBar r={r} />
              </section>
              <UsageTable r={r} />
              <Facts
                items={[
                  [t("aio.kind"), r.model_kind ?? "chat"],
                  [t("aio.attempts"), formatNumber(r.attempts ?? 1)],
                  [t("aio.finish_reason"), r.finish_reason ?? null],
                  [
                    t("aio.error_code"),
                    r.error_code ? <Mono key="k395">{r.error_code}</Mono> : null,
                  ],
                  [t("aio.app"), r.app ?? null],
                  [t("aio.tokens"), formatNumber(tokensOf(r.usage))],
                ]}
              />
              <Button
                variant="outline"
                className="self-start"
                render={<Link to={href(r.id) as "/"} />}
              >
                <ExternalLink aria-hidden />
                {t("aio.open_request")}
              </Button>
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

/** How the proxy recognised the conversation, with the detail on hover. */
export function IdentifiedBy({ value }: { value?: Conversation["identified_by"] }) {
  if (!value) return <span className="text-muted-foreground">–</span>;
  return (
    <Tip label={t(`aio.ident_${value}_hint` as MessageKey)}>
      <span
        // biome-ignore lint/a11y/noNoninteractiveTabindex: the hint must reach keyboard and touch users
        tabIndex={0}
        className="rounded-sm text-muted-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        {t(`aio.ident_${value}` as MessageKey)}
      </span>
    </Tip>
  );
}

/** The provider and model a conversation is pinned to (its last turn's). */
export function Pinned({ c }: { c: Conversation }) {
  if (!c.provider && !c.upstream_model) return <span className="text-muted-foreground">–</span>;
  return (
    <span className="flex min-w-0 items-baseline gap-1">
      {c.provider && <span className="shrink-0">{c.provider}</span>}
      {c.provider && c.upstream_model && <span className="text-muted-foreground">/</span>}
      {c.upstream_model && (
        <span className="truncate text-muted-foreground">{c.upstream_model}</span>
      )}
    </span>
  );
}
