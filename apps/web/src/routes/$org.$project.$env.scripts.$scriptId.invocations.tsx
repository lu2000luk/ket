// /scripts/$scriptId/invocations (08 §2.5, 03 §14): one view of the script's runs, after Vercel/Cloudflare/Axiom
// log explorers. One filter bar (search, hook/status/duration chips, Replayable and All logs toggles, a Live
// stream), the run list, and a drawer per run with its facts, error, logs, bridge calls, ctx, result and replay.
// "All logs" swaps the list for the log lines across runs; each line opens its run. Below the runs, the hooks it
// declares with deps (03 §6.4): their deps, TTL and hook output cache hit rate, and clearing the cache.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { History, Play, Rocket, Search, SquareTerminal } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  FilterBar,
  type FilterDef,
  LiveButton,
  ToggleChip,
  useUrlFilter,
} from "@/components/filter-bar";
import { RequestTraceLink } from "@/components/requests/parts";
import {
  Ago,
  Json,
  LogLines,
  Mono,
  parseJson,
  StatusBadge,
  useBase,
} from "@/components/scripts/parts";
import { Spans, TestResult } from "@/components/scripts/test-panel";
import { useScript } from "@/components/scripts/use-script";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tip } from "@/components/ui/tooltip";
import { invalidateOp, useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { formatUs, type Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/invocations")({
  component: Invocations,
});

const STATUSES = [
  "ok",
  "error",
  "timeout",
  "rejected",
  "shed",
  "circuit_open",
  "killed",
  "filtered",
  "effect_rejected",
] as const;

/** Duration chip values → `min_wall_us` and the label's duration. */
const SLOW: Record<string, [number, string]> = {
  "100ms": [100_000, "100 ms"],
  "1s": [1_000_000, "1 s"],
  "5s": [5_000_000, "5 s"],
};
const LEVELS = ["debug", "info", "warn", "error"];

type Row = Out<"script_invocations.list">["invocations"][number] & Record<string, unknown>;
const errorText = (r: Row) =>
  r.error ? String((r.error as { message?: string }).message ?? "") : "";

/** The search box's text, applied 300 ms after typing stops (600 req/min budget, 08 §3). */
function useDebounced(text: string) {
  const [value, setValue] = useState("");
  useEffect(() => {
    const id = setTimeout(() => setValue(text.trim()), 300);
    return () => clearTimeout(id);
  }, [text]);
  return value;
}

function Invocations() {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const [show, setShow] = useUrlFilter("show");
  const [replayable, setReplayable] = useUrlFilter("replayable");
  const [status] = useUrlFilter("status");
  const [hook] = useUrlFilter("hook");
  const [slow] = useUrlFilter("slow");
  const [level] = useUrlFilter("level");
  const logsView = show === "logs";
  const [text, setText] = useState("");
  const q = useDebounced(text);
  const [live, setLive] = useState(false);
  const [cursors, setCursors] = useState<string[]>([]);
  // `?inv=` (a dashboard action's "View invocation") opens that run
  const [inv] = useUrlFilter("inv");
  const [open, setOpen] = useState<string | null>(inv ?? null);
  const cached = useCachedHooks();
  const after = cursors.at(-1);
  const filterKey = [show, replayable, status, hook, slow, level, q].join("|");
  // any filter change starts again from the first page
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed on the filters only
  useEffect(() => setCursors([]), [filterKey]);

  // the hooks this script handles here, for the Hook chip (rows add any older hook still in the log)
  const handlers = useOpQuery<{ hooks?: { hook: string; handlers?: { script?: string }[] }[] }>(
    "script_handlers.list",
    { env_id: env.id },
    { enabled: !logsView },
  );

  const runs = useOpQuery<Out<"script_invocations.list">>(
    "script_invocations.list",
    {
      env_id: env.id,
      script_id: script.data?.id,
      limit: 50,
      ...(status ? { status: [status] } : {}),
      ...(hook ? { hook } : {}),
      ...(slow && SLOW[slow] ? { min_wall_us: SLOW[slow][0] } : {}),
      ...(q ? { q } : {}),
      ...(replayable ? { captured: true } : {}),
      ...(after ? { after } : {}),
    },
    {
      enabled: !!script.data?.id && !logsView,
      staleTime: 0,
      // shortcut: the live stream polls every 2 s; switch to the `tail:<env>:invocations` channel (08 §2.7)
      // once /socket exists
      refetchInterval: live && !after ? 2000 : false,
    },
  );
  const logs = useOpQuery<Out<"script_logs.query">>(
    "script_logs.query",
    {
      env_id: env.id,
      script_id: script.data?.id,
      spans: false,
      limit: 200,
      ...(level ? { level } : {}),
      ...(q ? { q } : {}),
      ...(after ? { after } : {}),
    },
    {
      enabled: !!script.data?.id && logsView,
      staleTime: 0,
      refetchInterval: live && !after ? 2000 : false,
    },
  );

  const rows = runs.data?.invocations as Row[] | undefined;
  const slug = script.data?.slug;
  const hooks = [
    ...new Set([
      ...(handlers.data?.hooks ?? [])
        .filter((h) => h.handlers?.some((x) => x.script === slug))
        .map((h) => h.hook),
      ...(rows ?? []).map((r) => r.hook ?? ""),
      ...(hook ? [hook] : []),
    ]),
  ]
    .filter(Boolean)
    .sort();

  const filters: FilterDef[] = logsView
    ? [{ key: "level", label: t("invocations.level"), options: LEVELS.map(opt) }]
    : [
        ...(hooks.length > 0
          ? [{ key: "hook", label: t("invocations.hook"), options: hooks.map(opt) }]
          : []),
        {
          key: "status",
          label: t("invocations.status"),
          options: STATUSES.map((s) => ({ value: s, label: s.replace(/_/g, " ") })),
        },
        {
          key: "slow",
          label: t("invocations.wall"),
          options: Object.entries(SLOW).map(([k, [, d]]) => ({
            value: k,
            label: t("invocations.slower_than", { d }),
          })),
        },
      ];
  const filtered = logsView ? !!(level || q) : !!(status || hook || slow || replayable || q);
  const next = logsView ? logs.data?.next : runs.data?.next;

  const toolbar = (
    <FilterBar filters={filters} end={<LiveButton live={live} onChange={setLive} />}>
      <div className="relative order-first w-full sm:w-64">
        <Search
          aria-hidden
          className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
        />
        <Input
          size="sm"
          type="search"
          aria-label={t("invocations.search")}
          className="ps-7"
          value={text}
          maxLength={200}
          onChange={(e) => setText(e.target.value)}
          placeholder={t(logsView ? "invocations.search_logs" : "invocations.search_runs")}
        />
      </div>
      {!logsView && (
        <ToggleChip
          pressed={!!replayable}
          onPressedChange={(v) => setReplayable(v ? "1" : undefined)}
        >
          <History aria-hidden />
          {t("invocations.replayable_chip")}
        </ToggleChip>
      )}
      <ToggleChip pressed={logsView} onPressedChange={(v) => setShow(v ? "logs" : undefined)}>
        {t("invocations.all_logs")}
      </ToggleChip>
    </FilterBar>
  );

  const pager = (cursors.length > 0 || next) && (
    <div className="flex justify-end gap-2">
      <Button
        variant="outline"
        size="sm"
        disabled={cursors.length === 0}
        onClick={() => setCursors((c) => c.slice(0, -1))}
      >
        {t("common.previous")}
      </Button>
      <Button
        variant="outline"
        size="sm"
        disabled={!next}
        onClick={() => next && setCursors((c) => [...c, next])}
      >
        {t(logsView ? "invocations.older_logs" : "common.next")}
      </Button>
    </div>
  );

  const at = rows?.findIndex((r) => r.inv_id === open) ?? -1;
  const step = (d: number) => {
    const r = rows?.[at + d];
    if (r?.inv_id) setOpen(r.inv_id);
  };

  return (
    <div className="flex flex-col gap-3">
      {logsView ? (
        <div className="flex flex-col gap-2">
          {toolbar}
          {logs.isError ? (
            <QueryError error={logs.error} retry={() => logs.refetch()} className="" />
          ) : !logs.data ? (
            <Skeleton className="h-64 w-full" />
          ) : logs.data.logs.length === 0 ? (
            <div className="rounded-xl border bg-card">
              <EmptyState
                variant={filtered ? "no-results" : "first-run"}
                title={t(filtered ? "invocations.no_logs_match" : "invocations.no_logs")}
              />
            </div>
          ) : (
            <LogLines
              label={t("invocations.logs")}
              className="max-h-[65vh]"
              lines={logs.data.logs.map((l) => ({
                key: `${l.inv_id}-${l.seq}-${l.ts}`,
                ts: l.ts,
                level: l.level,
                message: l.message,
                meta: l.inv_id && (
                  <button
                    type="button"
                    className="rounded-sm underline-offset-4 outline-none hover:text-foreground hover:underline focus-visible:ring-2 focus-visible:ring-ring"
                    onClick={() => setOpen(l.inv_id ?? null)}
                  >
                    {l.inv_id}
                  </button>
                ),
              }))}
            />
          )}
          {pager}
        </div>
      ) : runs.isError ? (
        <>
          {toolbar}
          <QueryError error={runs.error} retry={() => runs.refetch()} className="" />
        </>
      ) : (
        <DataGrid
          id="script-invocations"
          label={t("invocations.title")}
          columns={columns(setOpen)}
          rows={rows}
          loading={!runs.data}
          rowKey={(r) => r.inv_id ?? `${r.ts}`}
          onOpen={(r) => setOpen(r.inv_id ?? null)}
          toolbar={toolbar}
          empty={filtered ? <NoMatch /> : <NoRuns />}
          footer={pager}
        />
      )}
      {!logsView && cached.length > 0 && <CachedHooks hooks={cached} />}
      <Sheet open={open !== null} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup size="lg">
          {open && (
            <InvocationDetail
              invId={open}
              onPrev={at > 0 ? () => step(-1) : undefined}
              onNext={at >= 0 && rows && at < rows.length - 1 ? () => step(1) : undefined}
            />
          )}
        </SheetPopup>
      </Sheet>
    </div>
  );
}

const opt = (v: string) => ({ value: v, label: v });

interface CachedHook {
  hook: string;
  deps: string[];
  ttlMs: number | null;
}

/** The installed hooks of this script declared with deps (script_handlers.list), in registry order. */
function useCachedHooks(): CachedHook[] {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const q = useOpQuery<{
    hooks?: { hook: string; handlers?: Record<string, unknown>[] }[];
  }>("script_handlers.list", { env_id: env.id });
  const id = script.data?.id;
  return (q.data?.hooks ?? []).flatMap((h) =>
    (h.handlers ?? [])
      .filter((x) => x.script_id === id && Array.isArray(x.deps))
      .map((x) => ({
        hook: h.hook,
        deps: x.deps as string[],
        ttlMs: typeof x.cache_ttl_ms === "number" ? x.cache_ttl_ms : null,
      })),
  );
}

const DAY_MS = 86_400_000;
const formatTtl = (ms: number | null) =>
  ms === null
    ? t("invocations.cache_ttl_default")
    : ms % DAY_MS === 0
      ? t("invocations.cache_days", { n: ms / DAY_MS })
      : ms % 3_600_000 === 0
        ? t("invocations.cache_hours", { n: ms / 3_600_000 })
        : ms % 60_000 === 0
          ? t("invocations.cache_minutes", { n: ms / 60_000 })
          : t("invocations.cache_seconds", { n: Math.round(ms / 1000) });

function CachedHooks({ hooks }: { hooks: CachedHook[] }) {
  const { project, env } = Route.useRouteContext();
  const script = useScript();
  const qc = useQueryClient();
  const stats = useOpQuery<{
    hooks?: Record<string, { cache?: Record<string, number> }>;
  }>("script_handlers.stats", { env_id: env.id }, { staleTime: 0, refetchInterval: 10_000 });
  const clear = useOpMutation<{ cleared: number }>("script_cache.clear", {
    onSuccess: async (r) => {
      toast.success(t("invocations.cache_cleared", { n: r.cleared }));
      await invalidateOp(qc, "script_handlers.stats");
    },
    onError: (e) => toast.error(e),
  });

  return (
    <div className="flex flex-col gap-3">
      {can(project, "scripts:deploy") && (
        <div className="flex justify-end">
          <Button
            variant="outline"
            size="sm"
            loading={clear.isPending}
            onClick={() => clear.mutate({ env_id: env.id, script_id: script.data?.id })}
          >
            {t("invocations.cache_clear")}
          </Button>
        </div>
      )}
      {stats.isError && <QueryError error={stats.error} retry={() => stats.refetch()} />}
      <div className="overflow-x-auto">
        <Table aria-label={t("invocations.cache")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("invocations.hook")}</TableHead>
              <TableHead>{t("invocations.cache_deps")}</TableHead>
              <TableHead>{t("invocations.cache_ttl")}</TableHead>
              <TableHead className="text-end">{t("invocations.cache_hits")}</TableHead>
              <TableHead className="text-end">{t("invocations.cache_misses")}</TableHead>
              <TableHead className="text-end">{t("invocations.cache_hit_rate")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {hooks.map((h) => {
              const c = stats.data?.hooks?.[h.hook]?.cache ?? {};
              const hit = c.hit ?? 0;
              const miss = c.miss ?? 0;
              return (
                <TableRow key={h.hook}>
                  <TableCell className="max-w-64 truncate font-mono text-xs" title={h.hook}>
                    {h.hook}
                  </TableCell>
                  <TableCell className="max-w-96">
                    {h.deps.length === 0 ? (
                      <span className="text-muted-foreground text-xs">
                        {t("invocations.cache_no_deps")}
                      </span>
                    ) : (
                      <ul className="flex flex-wrap gap-1">
                        {h.deps.map((d) => (
                          <li
                            key={d}
                            className="max-w-full truncate rounded bg-muted px-1.5 font-mono text-muted-foreground text-xs"
                            title={d}
                          >
                            {d}
                          </li>
                        ))}
                      </ul>
                    )}
                  </TableCell>
                  <TableCell className="whitespace-nowrap text-muted-foreground">
                    {formatTtl(h.ttlMs)}
                  </TableCell>
                  <TableCell className="text-end tabular-nums">{formatNumber(hit)}</TableCell>
                  <TableCell className="text-end tabular-nums">{formatNumber(miss)}</TableCell>
                  <TableCell className="text-end tabular-nums">
                    {hit + miss === 0 ? "—" : `${Math.round((hit / (hit + miss)) * 100)} %`}
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </div>
    </div>
  );
}

function columns(open: (id: string | null) => void): Column<Row>[] {
  return [
    {
      id: "time",
      header: t("invocations.time"),
      // not the grid's flexible first column: the error column takes the free width instead
      className: "w-36 min-w-32 max-w-none",
      cell: (r) => (
        <button
          type="button"
          className="whitespace-nowrap rounded-sm text-start underline-offset-4 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          title={r.ts ? formatDateTime(r.ts) : undefined}
          onClick={() => open(r.inv_id ?? null)}
        >
          {r.ts ? <Ago at={r.ts} /> : r.inv_id}
          <span className="sr-only"> {t("invocations.open", { id: r.inv_id ?? "" })}</span>
        </button>
      ),
    },
    {
      id: "hook",
      header: t("invocations.hook"),
      className: "w-56 min-w-44",
      title: (r) => r.hook ?? undefined,
      cell: (r) => <span className="font-mono text-mono">{r.hook}</span>,
    },
    {
      id: "status",
      header: t("invocations.status"),
      className: "w-32 min-w-28",
      cell: (r) => (
        <span className="flex items-center gap-1.5">
          <StatusBadge status={r.status} />
          {r.ctx_ref && (
            <Tip label={t("invocations.replayable_chip")}>
              <History
                role="img"
                aria-label={t("invocations.replayable_chip")}
                className="size-3.5 text-muted-foreground"
              />
            </Tip>
          )}
          {r.cache === "hit" && (
            <span className="text-muted-foreground text-xs">{t("invocations.cache_hit")}</span>
          )}
        </span>
      ),
    },
    {
      id: "wall",
      header: t("invocations.wall"),
      numeric: true,
      className: "w-24 min-w-24",
      cell: (r) => formatUs(r.wall_us),
    },
    {
      id: "cpu",
      header: t("invocations.cpu"),
      numeric: true,
      className: "w-24 min-w-20",
      cell: (r) => (typeof r.cpu_us === "number" ? formatUs(r.cpu_us) : "—"),
    },
    {
      id: "error",
      header: t("invocations.error"),
      className: "w-full min-w-48 max-w-0",
      title: (r) => errorText(r) || undefined,
      cell: (r) =>
        errorText(r) ? (
          <span className="text-destructive-foreground">{errorText(r)}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];
}

function NoMatch() {
  return <EmptyState variant="no-results" title={t("invocations.empty")} />;
}

/** The unfiltered empty list: what to do next depends on whether the script runs in this env. */
function NoRuns() {
  const { project, env } = Route.useRouteContext();
  const base = useBase();
  const script = useScript();
  const href = `${base}/scripts/${script.data?.slug ?? ""}`;
  const deployed = script.data?.live?.some((d) => d.env_id === env.id);
  if (!deployed)
    return (
      <EmptyState
        title={t("invocations.not_deployed", { env: env.name })}
        action={
          can(project, "scripts:deploy") && (
            <Button size="sm" render={<Link to={href as "/"} search={{ deploy: true } as never} />}>
              <Rocket aria-hidden />
              {t("editor.deploy")}
            </Button>
          )
        }
      />
    );
  return (
    <EmptyState
      title={t("invocations.none_yet")}
      action={
        can(project, "scripts:write") && (
          <div className="flex flex-wrap justify-center gap-2">
            <Button size="sm" variant="outline" render={<Link to={href as "/"} />}>
              <Play aria-hidden />
              {t("invocations.run_test")}
            </Button>
            <Button size="sm" variant="ghost" render={<Link to={`${base}/scratchpad` as "/"} />}>
              <SquareTerminal aria-hidden />
              {t("invocations.open_scratchpad")}
            </Button>
          </div>
        )
      }
    />
  );
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section aria-label={title} className="flex min-w-0 flex-col gap-2">
      <h3 className="font-medium text-micro text-muted-foreground uppercase tracking-wide">
        {title}
      </h3>
      {children}
    </section>
  );
}

function InvocationDetail({
  invId,
  onPrev,
  onNext,
}: {
  invId: string;
  onPrev?: () => void;
  onNext?: () => void;
}) {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Out<"script_invocations.get">>("script_invocations.get", {
    env_id: env.id,
    inv_id: invId,
  });
  const replay = useOpMutation<Out<"scripts.test">>("scripts.test");
  const inv = q.data?.invocation as (Row & Record<string, unknown>) | undefined;
  const capture = q.data?.capture as
    | { ctx?: unknown; output?: { result?: unknown } | null }
    | null
    | undefined;
  const external = inv?.runtime === "external";
  // the first KiB of what the tool answered, kept on the delivery's log line (12 §5.6)
  const answer = external
    ? (q.data?.logs ?? [])
        .map((l) => (l as { attrs?: { response?: unknown } | null }).attrs?.response)
        .find((r): r is string => typeof r === "string" && r !== "")
    : undefined;
  const answerJson = answer === undefined ? null : parseJson(answer);
  const facts: [string, ReactNode][] = inv
    ? [
        [t("invocations.time"), inv.ts ? formatDateTime(inv.ts) : "—"],
        [t("invocations.wall"), formatUs(inv.wall_us)],
        ...((external
          ? [
              [t("scripts.runtime"), t("scripts.external")],
              [
                t("ext.ref"),
                <Mono key="ref">{inv.external_ref ? String(inv.external_ref) : ""}</Mono>,
              ],
            ]
          : [
              [t("invocations.cpu"), typeof inv.cpu_us === "number" ? formatUs(inv.cpu_us) : "—"],
              [
                t("invocations.bridge"),
                `${inv.bridge_calls ?? 0} · ${formatUs(Number(inv.bridge_us ?? 0))}`,
              ],
            ]) as [string, ReactNode][]),
        [t("deployments.version"), <Mono key="v">{String(inv.version_id ?? "")}</Mono>],
        [
          t("invocations.node"),
          `${inv.node ?? "—"}${inv.cold ? ` (${t("invocations.cold")})` : ""}`,
        ],
        ...(inv.cache
          ? ([[t("invocations.cache"), String(inv.cache)]] as [string, ReactNode][])
          : []),
      ]
    : [];

  return (
    <>
      <SheetHeader onPrev={onPrev} onNext={onNext}>
        <SheetTitle className="flex min-w-0 flex-wrap items-center gap-2">
          <span className="sr-only">{t("invocations.detail", { id: invId })}</span>
          <span aria-hidden className="truncate font-mono">
            {inv?.hook ?? invId}
          </span>
          {inv && <StatusBadge status={inv.status} />}
        </SheetTitle>
        <SheetDescription className="truncate font-mono">{invId}</SheetDescription>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : !q.data || !inv ? (
          <div className="flex flex-col gap-3" aria-busy="true">
            <Skeleton className="h-16 w-full" />
            <Skeleton className="h-40 w-full" />
          </div>
        ) : (
          <>
            <dl className="grid grid-cols-2 gap-x-4 gap-y-3 sm:grid-cols-3">
              {facts.map(([k, v]) => (
                <div key={k} className="flex min-w-0 flex-col gap-0.5">
                  <dt className="text-meta text-muted-foreground">{k}</dt>
                  <dd className="truncate tabular-nums">{v}</dd>
                </div>
              ))}
            </dl>
            {typeof inv.request_id === "string" && (
              <div className="flex">
                <RequestTraceLink requestId={inv.request_id} />
              </div>
            )}
            {inv.error && (
              <Section title={t("invocations.error")}>
                <Json value={inv.error} className="border-destructive/40" />
              </Section>
            )}
            <Section title={t("invocations.logs")}>
              {q.data.logs.length === 0 ? (
                <p className="text-body text-muted-foreground">{t("invocations.no_logs")}</p>
              ) : (
                <LogLines
                  label={t("invocations.logs")}
                  className="max-h-72"
                  lines={q.data.logs.map((l) => ({
                    key: String(l.seq),
                    level: l.level,
                    message: l.message,
                    ts: l.ts,
                  }))}
                />
              )}
            </Section>
            {answer !== undefined && (
              <Section title={t("ext.response")}>
                {answerJson?.ok ? (
                  <Json value={answerJson.value} />
                ) : (
                  <CodeBlock label={t("ext.response")} text={answer} />
                )}
              </Section>
            )}
            {q.data.spans.length > 0 && <Spans spans={q.data.spans} />}
            {capture?.ctx !== undefined && (
              <Section title={t("invocations.ctx")}>
                <Json value={capture.ctx} />
              </Section>
            )}
            {capture?.output?.result !== undefined && (
              <Section title={t("invocations.result")}>
                <Json value={capture.output.result} />
              </Section>
            )}
            {replay.isError && (
              <p role="alert" className="text-body text-destructive-foreground">
                {replay.error.message}
              </p>
            )}
            {replay.data && (
              <Section title={t("invocations.replay_result")}>
                <TestResult result={replay.data} />
              </Section>
            )}
          </>
        )}
      </SheetBody>
      {can(project, "scripts:write") && inv?.ctx_ref && (
        <SheetFooter>
          <Button
            loading={replay.isPending}
            onClick={() => replay.mutate({ env_id: env.id, from: { inv_id: invId } })}
          >
            {t("invocations.replay")}
          </Button>
        </SheetFooter>
      )}
    </>
  );
}
