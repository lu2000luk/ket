// /scripts/$scriptId/invocations (08 §2.5, 03 §14): the invocation log (status, durations, CPU, errors) with
// filters and a live tail, one invocation's logs, bridge-span trace and captured ctx with replay, and log search.
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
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

function Invocations() {
  return (
    <Tabs defaultValue="invocations" className="p-6">
      <TabsList>
        <TabsTab value="invocations">{t("invocations.title")}</TabsTab>
        <TabsTab value="logs">{t("invocations.logs")}</TabsTab>
      </TabsList>
      <TabsPanel value="invocations" className="mt-4">
        <InvocationList />
      </TabsPanel>
      <TabsPanel value="logs" className="mt-4">
        <LogSearch />
      </TabsPanel>
    </Tabs>
  );
}

function InvocationList() {
  const { env } = Route.useRouteContext();
  const script = useScript();
  const [status, setStatus] = useState("all");
  const [hook, setHook] = useState("");
  const [captured, setCaptured] = useState(false);
  const [live, setLive] = useState(false);
  const [cursors, setCursors] = useState<string[]>([]);
  const [open, setOpen] = useState<string | null>(null);
  const after = cursors.at(-1);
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
        <Field className="w-64">
          <FieldLabel>{t("invocations.hook")}</FieldLabel>
          <Input
            value={hook}
            onChange={(e) => {
              setHook(e.target.value);
              setCursors([]);
            }}
            placeholder="crash.report"
          />
        </Field>
        <div className="flex items-center gap-2 pb-1 text-sm">
          <Switch
            checked={captured}
            onCheckedChange={setCaptured}
            aria-label={t("invocations.captured")}
          />
          {t("invocations.captured")}
        </div>
        <div className="flex items-center gap-2 pb-1 text-sm">
          <Switch checked={live} onCheckedChange={setLive} aria-label={t("invocations.live")} />
          {t("invocations.live")}
        </div>
      </div>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : q.data.invocations.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("invocations.empty")}</p>
      ) : (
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
                    className="text-start underline-offset-4 hover:underline"
                    onClick={() => setOpen(r.inv_id ?? null)}
                    aria-label={t("invocations.open", { id: r.inv_id ?? "" })}
                  >
                    {r.ts ? formatDateTime(r.ts) : r.inv_id}
                  </button>
                </TableCell>
                <TableCell className="font-mono text-xs">{r.hook}</TableCell>
                <TableCell>
                  <StatusBadge status={r.status} />
                  {r.ctx_ref && (
                    <span className="ms-1 text-muted-foreground text-xs">
                      {t("invocations.replayable")}
                    </span>
                  )}
                </TableCell>
                <TableCell className="text-end tabular-nums">{formatUs(r.wall_us)}</TableCell>
                <TableCell className="text-end tabular-nums">
                  {typeof r.cpu_us === "number" ? formatUs(r.cpu_us) : "—"}
                </TableCell>
                <TableCell className="max-w-80 truncate text-xs">
                  {r.error ? String((r.error as { message?: string }).message ?? "") : ""}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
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
          <DialogTitle>{t("invocations.detail", { id: invId })}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          {q.isError ? (
            <QueryError error={q.error} />
          ) : !q.data || !inv ? (
            <Skeleton className="h-40 w-full" />
          ) : (
            <>
              <dl className="grid grid-cols-4 gap-2 text-xs">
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
                  ] as const
                ).map(([k, v]) => (
                  <div key={k} className="rounded border p-2">
                    <dt className="text-muted-foreground">{k}</dt>
                    <dd className="truncate font-mono">{String(v ?? "—")}</dd>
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
                      <li key={l.seq}>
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
  const logs = useOpQuery<Out<"script_logs.query">>(
    "script_logs.query",
    {
      env_id: env.id,
      script_id: script.data?.id,
      level,
      spans: false,
      limit: 200,
      ...(q ? { q } : {}),
    },
    { enabled: !!script.data?.id, staleTime: 0 },
  );
  return (
    <div className="flex flex-col gap-4">
      <form
        className="flex items-end gap-3"
        onSubmit={(e: FormEvent) => {
          e.preventDefault();
          setQ(text.trim());
        }}
      >
        <ChoiceField
          className="w-40"
          label={t("invocations.level")}
          value={level}
          onChange={setLevel}
          choices={["debug", "info", "warn", "error"].map((l) => ({ value: l, label: l }))}
        />
        <Field className="w-80">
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
          className="flex flex-col gap-0.5 rounded-md border bg-muted p-2 font-mono text-xs"
        >
          {logs.data.logs.map((l) => (
            <li key={`${l.inv_id}-${l.seq}-${l.ts}`}>
              <span className="text-muted-foreground">
                {l.ts ? formatDateTime(l.ts) : ""} {l.level}
              </span>{" "}
              {l.message} <span className="text-muted-foreground">{l.inv_id}</span>
            </li>
          ))}
        </ol>
      )}
    </div>
  );
}
