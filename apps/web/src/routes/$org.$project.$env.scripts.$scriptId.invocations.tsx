// /scripts/$scriptId/invocations (08 §2.5, 03 §14): the invocation log (status, durations, CPU, errors) with
// filters and a live tail, one invocation's logs, bridge-span trace and captured ctx with replay, log search, and the
// hooks it declares with deps (03 §6.4): their deps, TTL and hook output cache hit rate, and clearing the cache.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useEffect, useState } from "react";
import { ChoiceField, Json, StatusBadge } from "@/components/scripts/parts";
import { Spans, TestResult } from "@/components/scripts/test-panel";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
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

type Row = Out<"script_invocations.list">["invocations"][number] & Record<string, unknown>;

function Invocations() {
  const cached = useCachedHooks();
  return (
    <Tabs defaultValue="invocations" className="p-6">
      <TabsList>
        <TabsTab value="invocations">{t("invocations.title")}</TabsTab>
        <TabsTab value="logs">{t("invocations.logs")}</TabsTab>
        {cached.length > 0 && <TabsTab value="cache">{t("invocations.cache")}</TabsTab>}
      </TabsList>
      <TabsPanel value="invocations" className="mt-4">
        <InvocationList />
      </TabsPanel>
      <TabsPanel value="logs" className="mt-4">
        <LogSearch />
      </TabsPanel>
      {cached.length > 0 && (
        <TabsPanel value="cache" className="mt-4">
          <CachedHooks hooks={cached} />
        </TabsPanel>
      )}
    </Tabs>
  );
}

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

function InvocationList() {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const [status, setStatus] = useState("all");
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
  const q = useOpQuery<Out<"script_invocations.list">>(
    "script_invocations.list",
    {
      env_id: env.id,
      script_id: script.data?.id,
      limit: 50,
      ...(status !== "all" ? { status: [status] } : {}),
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

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-end gap-3">
        <ChoiceField
          className="w-48"
          label={t("invocations.status")}
          value={status}
          onChange={(v) => {
            setStatus(v);
            setCursors([]);
          }}
          choices={[
            { value: "all", label: t("invocations.all") },
            ...STATUSES.map((s) => ({ value: s, label: s.replace(/_/g, " ") })),
          ]}
        />
        <Field className="w-full sm:w-64">
          <FieldLabel>{t("invocations.hook")}</FieldLabel>
          <Input
            value={hookText}
            onChange={(e) => setHookText(e.target.value)}
            placeholder="crash.report"
          />
        </Field>
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
        <label className="flex cursor-pointer items-center gap-2 pb-1 text-sm">
          <Switch
            checked={captured}
            onCheckedChange={(v) => {
              setCaptured(v);
              setCursors([]);
            }}
          />
          {t("invocations.captured")}
        </label>
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
        <label className="flex cursor-pointer items-center gap-2 pb-1 text-sm">
          <Switch checked={live} onCheckedChange={setLive} />
          {t("invocations.live")}
        </label>
      </div>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : q.data.invocations.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("invocations.empty")}</p>
      ) : (
        <div className="overflow-x-auto">
          <Table aria-label={t("invocations.title")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("invocations.time")}</TableHead>
                <TableHead>{t("invocations.hook")}</TableHead>
                <TableHead>{t("invocations.status")}</TableHead>
                <TableHead className="text-end">{t("invocations.wall")}</TableHead>
                <TableHead className="text-end">{t("invocations.cpu")}</TableHead>
                <TableHead>{t("invocations.error")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(q.data.invocations as Row[]).map((r) => (
                <TableRow key={r.inv_id}>
                  <TableCell>
                    <button
                      type="button"
                      className="whitespace-nowrap rounded-sm text-start underline-offset-4 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
                      onClick={() => setOpen(r.inv_id ?? null)}
                    >
                      {r.ts ? formatDateTime(r.ts) : r.inv_id}
                      <span className="sr-only">
                        {" "}
                        {t("invocations.open", { id: r.inv_id ?? "" })}
                      </span>
                    </button>
                  </TableCell>
                  <TableCell
                    className="max-w-56 truncate font-mono text-xs"
                    title={r.hook ?? undefined}
                  >
                    {r.hook}
                  </TableCell>
                  <TableCell>
                    <StatusBadge status={r.status} />
                    {r.ctx_ref && (
                      <span className="ms-1 text-muted-foreground text-xs">
                        {t("invocations.replayable")}
                      </span>
                    )}
                    {r.cache === "hit" && (
                      <span className="ms-1 text-muted-foreground text-xs">
                        {t("invocations.cache_hit")}
                      </span>
                    )}
                  </TableCell>
                  <TableCell className="text-end tabular-nums">{formatUs(r.wall_us)}</TableCell>
                  <TableCell className="text-end tabular-nums">
                    {typeof r.cpu_us === "number" ? formatUs(r.cpu_us) : "—"}
                  </TableCell>
                  <TableCell
                    className="max-w-80 truncate text-xs"
                    title={
                      r.error ? String((r.error as { message?: string }).message ?? "") : undefined
                    }
                  >
                    {r.error ? String((r.error as { message?: string }).message ?? "") : ""}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </div>
      )}
      <div className="flex gap-2">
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
      {open && <InvocationDialog invId={open} onClose={() => setOpen(null)} />}
    </div>
  );
}

function InvocationDialog({ invId, onClose }: { invId: string; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Out<"script_invocations.get">>("script_invocations.get", {
    env_id: env.id,
    inv_id: invId,
  });
  const replay = useOpMutation<Out<"scripts.test">>("scripts.test");
  const inv = q.data?.invocation as (Row & Record<string, unknown>) | undefined;

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-4xl">
        <DialogHeader>
          <DialogTitle className="break-all">{t("invocations.detail", { id: invId })}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {q.isError ? (
            <QueryError error={q.error} />
          ) : !q.data || !inv ? (
            <Skeleton className="h-40 w-full" />
          ) : (
            <>
              <dl className="grid grid-cols-2 gap-2 text-xs sm:grid-cols-4">
                {(
                  [
                    ["hook", inv.hook],
                    ["status", inv.status],
                    ["ts", inv.ts],
                    ["version", inv.version_id],
                    ["wall", formatUs(inv.wall_us)],
                    ["cpu", typeof inv.cpu_us === "number" ? formatUs(inv.cpu_us) : "—"],
                    [
                      "bridge",
                      `${inv.bridge_calls ?? 0} · ${formatUs(Number(inv.bridge_us ?? 0))}`,
                    ],
                    ["node", `${inv.node ?? ""} ${inv.cold ? "(cold)" : ""}`],
                    ...(inv.cache ? ([["cache", inv.cache]] as const) : []),
                  ] as const
                ).map(([k, v]) => (
                  <div key={k} className="min-w-0 rounded border p-2">
                    <dt className="text-muted-foreground">{k}</dt>
                    <dd className="truncate font-mono" title={String(v ?? "")}>
                      {String(v ?? "—")}
                    </dd>
                  </div>
                ))}
              </dl>
              {inv.error && <Json value={inv.error} />}
              <section aria-label={t("invocations.logs")}>
                <h3 className="mb-1 font-medium text-sm">{t("invocations.logs")}</h3>
                {q.data.logs.length === 0 ? (
                  <p className="text-muted-foreground text-sm">{t("invocations.no_logs")}</p>
                ) : (
                  <ol className="max-h-64 overflow-auto rounded-md border bg-muted p-2 font-mono text-xs">
                    {q.data.logs.map((l) => (
                      <li key={l.seq} className="whitespace-pre-wrap break-all">
                        <span className="text-muted-foreground">{l.level}</span> {l.message}
                      </li>
                    ))}
                  </ol>
                )}
              </section>
              {q.data.spans.length > 0 && <Spans spans={q.data.spans} />}
              {q.data.capture && (
                <details>
                  <summary className="cursor-pointer text-sm">{t("invocations.capture")}</summary>
                  <Json value={q.data.capture} />
                </details>
              )}
              {replay.isError && (
                <p role="alert" className="text-destructive-foreground text-sm">
                  {replay.error.message}
                </p>
              )}
              {replay.data && <TestResult result={replay.data} />}
            </>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
          {can(project, "scripts:write") && inv?.ctx_ref && (
            <Button
              loading={replay.isPending}
              onClick={() => replay.mutate({ env_id: env.id, from: { inv_id: invId } })}
            >
              {t("invocations.replay")}
            </Button>
          )}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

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
    <div className="flex flex-col gap-4">
      <form
        className="flex flex-wrap items-end gap-3"
        onSubmit={(e: FormEvent) => {
          e.preventDefault();
          setQ(text.trim());
          setCursors([]);
        }}
      >
        <ChoiceField
          className="w-40"
          label={t("invocations.level")}
          value={level}
          onChange={(v) => {
            setLevel(v);
            setCursors([]);
          }}
          choices={["debug", "info", "warn", "error"].map((l) => ({ value: l, label: l }))}
        />
        <Field className="w-full sm:w-80">
          <FieldLabel>{t("invocations.search")}</FieldLabel>
          <Input value={text} onChange={(e) => setText(e.target.value)} maxLength={200} />
        </Field>
        <Button type="submit" variant="outline">
          {t("invocations.search")}
        </Button>
      </form>
      {logs.isError ? (
        <QueryError error={logs.error} />
      ) : !logs.data ? (
        <Skeleton className="h-40 w-full" />
      ) : logs.data.logs.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("invocations.no_logs")}</p>
      ) : (
        <ol
          aria-label={t("invocations.logs")}
          className="flex max-h-[60vh] flex-col gap-0.5 overflow-auto rounded-md border bg-muted p-2 font-mono text-xs"
        >
          {logs.data.logs.map((l) => (
            <li key={`${l.inv_id}-${l.seq}-${l.ts}`} className="whitespace-pre-wrap break-all">
              <span className="text-muted-foreground">
                {l.ts ? formatDateTime(l.ts) : ""} {l.level}
              </span>{" "}
              {l.message} <span className="text-muted-foreground">{l.inv_id}</span>
            </li>
          ))}
        </ol>
      )}
      {(cursors.length > 0 || logs.data?.next) && (
        <div className="flex gap-2">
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
