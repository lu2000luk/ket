// /scripts/$scriptId/invocations (08 §2.5, 03 §14): the invocation log (status, durations, CPU, errors) with URL-synced
// status filter, hook search, replayable-only and a live tail; one invocation in a drawer (facts, logs, bridge-span
// trace, captured ctx, replay); and the log search across invocations.
import { createFileRoute } from "@tanstack/react-router";
import { History, Radio, Search } from "lucide-react";
import { type FormEvent, type ReactNode, useEffect, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, type FilterDef, useUrlFilter } from "@/components/filter-bar";
import { Ago, Json, LogLines, Mono, StatusBadge } from "@/components/scripts/parts";
import { Spans, TestResult } from "@/components/scripts/test-panel";
import { useScript } from "@/components/scripts/use-script";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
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
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
import { formatUs, type Out } from "@/lib/scripts";
import { can } from "@/lib/session";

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

type Row = Out<"script_invocations.list">["invocations"][number] & Record<string, unknown>;
const errorText = (r: Row) =>
  r.error ? String((r.error as { message?: string }).message ?? "") : "";

function Invocations() {
  return (
    <Tabs defaultValue="invocations" className="flex flex-col gap-4">
      <TabsList className="w-fit">
        <TabsTab value="invocations">{t("invocations.title")}</TabsTab>
        <TabsTab value="logs">{t("invocations.logs")}</TabsTab>
      </TabsList>
      <TabsPanel value="invocations">
        <InvocationList />
      </TabsPanel>
      <TabsPanel value="logs">
        <LogSearch />
      </TabsPanel>
    </Tabs>
  );
}

function InvocationList() {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const [status] = useUrlFilter("status");
  const [hookText, setHookText] = useState("");
  const [hook, setHook] = useState("");
  const [captured, setCaptured] = useState(false);
  const [live, setLive] = useState(false);
  const [cursors, setCursors] = useState<string[]>([]);
  const [open, setOpen] = useState<string | null>(null);
  const after = cursors.at(-1);
  // the hook filter queries 300 ms after typing stops, not per keystroke (600 req/min budget, 08 §3)
  useEffect(() => {
    const id = setTimeout(() => {
      setHook(hookText.trim());
      setCursors([]);
    }, 300);
    return () => clearTimeout(id);
  }, [hookText]);
  // a new status filter starts again from the first page
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed on the filter only
  useEffect(() => setCursors([]), [status]);
  const q = useOpQuery<Out<"script_invocations.list">>(
    "script_invocations.list",
    {
      env_id: env.id,
      script_id: script.data?.id,
      limit: 50,
      ...(status ? { status: [status] } : {}),
      ...(hook ? { hook } : {}),
      ...(captured ? { captured: true } : {}),
      ...(after ? { after } : {}),
    },
    {
      enabled: !!script.data?.id,
      staleTime: 0,
      // shortcut: the live tail polls the list every 2 s; switch to the `tail:<env>:invocations` channel (08 §2.7)
      // once /socket exists
      refetchInterval: live && !after ? 2000 : false,
    },
  );

  const filters: FilterDef[] = [
    {
      key: "status",
      label: t("invocations.status"),
      options: STATUSES.map((s) => ({ value: s, label: s.replace(/_/g, " ") })),
    },
  ];
  const rows = q.data?.invocations as Row[] | undefined;
  const filtered = !!(status || hook || captured);

  const columns: Column<Row>[] = [
    {
      id: "time",
      header: t("invocations.time"),
      // not the grid's flexible first column: the error column takes the free width instead
      className: "w-36 min-w-28 max-w-none",
      cell: (r) => (
        <button
          type="button"
          className="whitespace-nowrap rounded-sm text-start underline-offset-4 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          title={r.ts ? formatDateTime(r.ts) : undefined}
          onClick={() => setOpen(r.inv_id ?? null)}
        >
          {r.ts ? <Ago at={r.ts} /> : r.inv_id}
          <span className="sr-only"> {t("invocations.open", { id: r.inv_id ?? "" })}</span>
        </button>
      ),
    },
    {
      id: "hook",
      header: t("invocations.hook"),
      className: "w-48",
      title: (r) => r.hook ?? undefined,
      cell: (r) => <span className="font-mono text-mono">{r.hook}</span>,
    },
    {
      id: "status",
      header: t("invocations.status"),
      className: "w-40",
      cell: (r) => (
        <span className="flex items-center gap-1.5">
          <StatusBadge status={r.status} />
          {r.ctx_ref && (
            <Tip label={t("invocations.replayable")}>
              <span className="inline-flex items-center gap-1 text-micro text-muted-foreground">
                <History aria-hidden className="size-3" />
                <span className="sr-only sm:not-sr-only">{t("invocations.replayable")}</span>
              </span>
            </Tip>
          )}
        </span>
      ),
    },
    {
      id: "wall",
      header: t("invocations.wall"),
      numeric: true,
      className: "w-28",
      cell: (r) => formatUs(r.wall_us),
    },
    {
      id: "cpu",
      header: t("invocations.cpu"),
      numeric: true,
      className: "w-24",
      cell: (r) => (typeof r.cpu_us === "number" ? formatUs(r.cpu_us) : "—"),
    },
    {
      id: "error",
      header: t("invocations.error"),
      className: "w-full max-w-0",
      title: (r) => errorText(r) || undefined,
      cell: (r) =>
        errorText(r) ? (
          <span className="text-destructive-foreground">{errorText(r)}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
  ];

  return (
    <div className="flex flex-col gap-3">
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="script-invocations"
          label={t("invocations.title")}
          columns={columns}
          rows={rows}
          loading={!q.data}
          rowKey={(r) => r.inv_id ?? `${r.ts}`}
          onOpen={(r) => setOpen(r.inv_id ?? null)}
          toolbar={
            <FilterBar
              filters={filters}
              end={
                // biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label
                <label className="flex cursor-pointer items-center gap-2 text-body">
                  <Switch checked={live} onCheckedChange={setLive} />
                  <span className="flex items-center gap-1.5">
                    <Radio
                      aria-hidden
                      className={live ? "size-3.5 text-success-foreground" : "size-3.5 opacity-60"}
                    />
                    {t("invocations.live")}
                  </span>
                </label>
              }
            >
              <div className="relative w-full sm:w-56">
                <Search
                  aria-hidden
                  className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
                />
                <Input
                  size="sm"
                  aria-label={t("invocations.hook")}
                  className="ps-7 font-mono"
                  value={hookText}
                  onChange={(e) => setHookText(e.target.value)}
                  placeholder="crash.report"
                />
              </div>
              {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
              <label className="flex cursor-pointer items-center gap-2 text-body">
                <Switch
                  checked={captured}
                  onCheckedChange={(v) => {
                    setCaptured(v);
                    setCursors([]);
                  }}
                />
                {t("invocations.captured")}
              </label>
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={filtered ? "no-results" : "first-run"}
              title={t(filtered ? "invocations.empty" : "invocations.none_yet")}
              description={t(filtered ? "invocations.empty_body" : "invocations.none_yet_body")}
            />
          }
          footer={
            (cursors.length > 0 || q.data?.next) && (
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
                  disabled={!q.data?.next}
                  onClick={() => q.data?.next && setCursors((c) => [...c, q.data.next as string])}
                >
                  {t("common.next")}
                </Button>
              </div>
            )
          }
        />
      )}
      <InvocationSheet invId={open} onClose={() => setOpen(null)} />
    </div>
  );
}

function InvocationSheet({ invId, onClose }: { invId: string | null; onClose: () => void }) {
  return (
    <Sheet open={invId !== null} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:44rem]">
        {invId && <InvocationDetail invId={invId} />}
      </SheetPopup>
    </Sheet>
  );
}

function InvocationDetail({ invId }: { invId: string }) {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Out<"script_invocations.get">>("script_invocations.get", {
    env_id: env.id,
    inv_id: invId,
  });
  const replay = useOpMutation<Out<"scripts.test">>("scripts.test");
  const inv = q.data?.invocation as (Row & Record<string, unknown>) | undefined;
  const facts: [string, ReactNode][] = inv
    ? [
        [t("invocations.time"), inv.ts ? formatDateTime(inv.ts) : "—"],
        [t("invocations.wall"), formatUs(inv.wall_us)],
        [t("invocations.cpu"), typeof inv.cpu_us === "number" ? formatUs(inv.cpu_us) : "—"],
        [
          t("invocations.bridge"),
          `${inv.bridge_calls ?? 0} · ${formatUs(Number(inv.bridge_us ?? 0))}`,
        ],
        [t("deployments.version"), <Mono key="v">{String(inv.version_id ?? "")}</Mono>],
        [
          t("invocations.node"),
          `${inv.node ?? "—"}${inv.cold ? ` (${t("invocations.cold")})` : ""}`,
        ],
      ]
    : [];

  return (
    <>
      <SheetHeader>
        <SheetTitle className="flex min-w-0 flex-wrap items-center gap-2">
          <span className="sr-only">{t("invocations.detail", { id: invId })}</span>
          <span aria-hidden className="truncate font-mono">
            {invId}
          </span>
          {inv && <StatusBadge status={inv.status} />}
        </SheetTitle>
        <SheetDescription className="font-mono">{inv?.hook ?? " "}</SheetDescription>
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
            {inv.error && <Json value={inv.error} className="border-destructive/40" />}
            <section aria-label={t("invocations.logs")} className="flex flex-col gap-2">
              <h3 className="text-section">{t("invocations.logs")}</h3>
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
            </section>
            {q.data.spans.length > 0 && <Spans spans={q.data.spans} />}
            {q.data.capture && (
              <details className="text-body">
                <summary className="w-fit cursor-pointer rounded-sm font-medium outline-none focus-visible:ring-2 focus-visible:ring-ring">
                  {t("invocations.capture")}
                </summary>
                <Json value={q.data.capture} className="mt-2" />
              </details>
            )}
            {replay.isError && (
              <p role="alert" className="text-body text-destructive-foreground">
                {replay.error.message}
              </p>
            )}
            {replay.data && (
              <section className="flex flex-col gap-2">
                <h3 className="text-section">{t("invocations.replay_result")}</h3>
                <TestResult result={replay.data} />
              </section>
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

const LEVELS = ["debug", "info", "warn", "error"];

function LogSearch() {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const [level, setLevel] = useState("info");
  const [text, setText] = useState("");
  const [q, setQ] = useState("");
  const [cursors, setCursors] = useState<string[]>([]);
  const after = cursors.at(-1);
  const logs = useOpQuery<Out<"script_logs.query">>(
    "script_logs.query",
    {
      env_id: env.id,
      script_id: script.data?.id,
      level,
      spans: false,
      limit: 200,
      ...(q ? { q } : {}),
      ...(after ? { after } : {}),
    },
    { enabled: !!script.data?.id, staleTime: 0 },
  );
  return (
    <div className="flex flex-col gap-3">
      <form
        className="flex flex-wrap items-center gap-2"
        onSubmit={(e: FormEvent) => {
          e.preventDefault();
          setQ(text.trim());
          setCursors([]);
        }}
      >
        <Select
          items={LEVELS.map((l) => ({ value: l, label: l }))}
          value={level}
          onValueChange={(v) => {
            setLevel(String(v ?? "info"));
            setCursors([]);
          }}
        >
          <SelectTrigger size="sm" aria-label={t("invocations.level")} className="w-36">
            <span className="text-muted-foreground">{t("invocations.level_short")}</span>
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {LEVELS.map((l) => (
              <SelectItem key={l} value={l}>
                {l}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
        <div className="relative w-full sm:w-80">
          <Search
            aria-hidden
            className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
          />
          <Input
            size="sm"
            type="search"
            aria-label={t("invocations.search")}
            placeholder={t("invocations.search_placeholder")}
            className="ps-7"
            value={text}
            onChange={(e) => setText(e.target.value)}
            maxLength={200}
          />
        </div>
        <Button type="submit" size="sm" variant="outline">
          {t("invocations.search")}
        </Button>
      </form>
      {logs.isError ? (
        <QueryError error={logs.error} retry={() => logs.refetch()} className="" />
      ) : !logs.data ? (
        <Skeleton className="h-64 w-full" />
      ) : logs.data.logs.length === 0 ? (
        <EmptyState
          variant={q ? "no-results" : "first-run"}
          title={t("invocations.no_logs")}
          description={t(q ? "invocations.no_logs_match" : "invocations.no_logs_body")}
        />
      ) : (
        <LogLines
          label={t("invocations.logs")}
          className="max-h-[65vh]"
          lines={logs.data.logs.map((l) => ({
            key: `${l.inv_id}-${l.seq}-${l.ts}`,
            ts: l.ts,
            level: l.level,
            message: l.message,
            meta: l.inv_id,
          }))}
        />
      )}
      {(cursors.length > 0 || logs.data?.next) && (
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
            disabled={!logs.data?.next}
            onClick={() => {
              const next = logs.data?.next;
              if (next) setCursors((c) => [...c, next]);
            }}
          >
            {t("invocations.older_logs")}
          </Button>
        </div>
      )}
    </div>
  );
}
