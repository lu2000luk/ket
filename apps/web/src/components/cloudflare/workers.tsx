// Cloudflare → Workers (28 §8.4, #588): every Worker of the connection with what it exports and where, those a deploy
// took the export from, its Wrangler lines, turning it on or off, reading its metrics, and Tail Workers for the ones
// that cannot export.
import { Activity, Power, PowerOff } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { Ago, Facts, Section, useSave } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertAction, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type Streams, type Worker, workerKey } from "@/lib/cloudflare";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { AccountChoice } from "./api-steps";
import { WorkerState } from "./overview";
import type { CfContext } from "./page";
import { type Format, FormatSwitch, Middle, WranglerLines } from "./parts";
import { RunState } from "./step";

type WorkersPage = Out<"cloudflare_workers.list">;
const STATES = ["exporting", "removed", "off", "gone"] as const;

export function CloudflareWorkers({ c }: { c: CfContext }) {
  const id = c.install?.id ?? "";
  const target = { ...c.scope, id };
  const [text, setText] = useState("");
  const q = useDebounced(text.trim(), 250);
  const [state, setState] = useState("");
  const [open, setOpen] = useState<Worker | null>(null);
  const [tail, setTail] = useState(false);
  const list = useOpPages<WorkersPage>("cloudflare_workers.list", {
    ...target,
    limit: 100,
    ...(q ? { q } : {}),
    ...(state ? { state } : {}),
  });
  const rows = list.data?.pages.flatMap((p) => p.workers ?? []);
  const removed = useOpQuery<WorkersPage>("cloudflare_workers.list", {
    ...target,
    state: "removed",
    limit: 100,
  });
  const lost = removed.data?.workers ?? [];
  const disable = useOpMutation<Out<"cloudflare_workers.disable">>("cloudflare_workers.disable", {
    onSuccess: (r) => {
      const failed = r.workers?.find((w) => !w.ok);
      if (failed) toast.error(new Error(failed.error ?? t("cf.failed")));
      else toast.success(t("cf.turned_off"));
    },
    onError: (e) => toast.error(e),
  });
  const track = useSave("cloudflare_workers.track", undefined, t("cf.tracking"));
  const streams = useOpQuery<Streams>("cloudflare_metrics.streams", { org_id: c.org.id, id });
  const tracked = new Set((streams.data?.workers ?? []).map(workerKey));
  const actions = (w: Worker) => [
    c.admin &&
      w.state !== "gone" && {
        id: "on",
        label: t(w.state === "exporting" ? "cf.change_export" : "cf.turn_on_export"),
        icon: <Power aria-hidden />,
        onSelect: () => c.connect({ step: "workers", picked: [workerKey(w)] }),
      },
    c.track &&
      w.state !== "gone" &&
      !tracked.has(workerKey(w)) && {
        id: "track",
        label: t("cf.track"),
        icon: <Activity aria-hidden />,
        onSelect: () =>
          track.mutate({
            org_id: c.org.id,
            id,
            env_id: c.env.id,
            account_id: w.account_id,
            script: w.script,
          }),
      },
    copyAction("name", t("cf.copy_name"), w.script ?? ""),
    c.admin &&
      w.state === "exporting" && {
        id: "off",
        label: t("cf.turn_off_export"),
        icon: <PowerOff aria-hidden />,
        destructive: true as const,
        confirm: {
          title: t("cf.turn_off_title", { worker: w.script ?? "" }),
          description: t("cf.turn_off_body"),
        },
        onSelect: () =>
          disable.mutateAsync({ ...target, account_id: w.account_id, scripts: [w.script] }),
      },
  ];
  const columns: Column<Worker>[] = [
    {
      id: "script",
      header: t("cf.worker"),
      className: "min-w-48",
      title: (w) => w.script,
      cell: (w) => <Middle>{w.script ?? ""}</Middle>,
    },
    { id: "state", header: t("cf.export"), cell: (w) => <WorkerState state={w.state} /> },
    { id: "traces", header: t("cf.signal_traces"), cell: (w) => <Signal s={w.traces} /> },
    { id: "logs", header: t("cf.signal_logs"), cell: (w) => <Signal s={w.logs} /> },
    {
      id: "deployed",
      header: t("cf.deployed"),
      className: "max-lg:hidden",
      cell: (w) => <Ago at={w.deployed_at} />,
    },
    {
      id: "account",
      header: t("cf.account"),
      defaultHidden: true,
      title: (w) => w.account_id,
      cell: (w) => <span className="font-mono text-mono">{w.account_id}</span>,
    },
  ];
  return (
    <>
      {lost.length > 0 && (
        <Alert variant="warning">
          <PowerOff aria-hidden />
          <AlertTitle className="[overflow-wrap:anywhere]">
            {t("cf.lost_export", {
              workers: lost
                .slice(0, 3)
                .map((w) => w.script)
                .concat(lost.length > 3 ? [`+${formatNumber(lost.length - 3)}`] : [])
                .join(", "),
            })}
          </AlertTitle>
          {c.admin && (
            <AlertAction>
              <Button
                size="xs"
                variant="outline"
                onClick={() => c.connect({ step: "workers", picked: lost.map(workerKey) })}
              >
                {t("cf.turn_on_again")}
              </Button>
            </AlertAction>
          )}
        </Alert>
      )}
      {/* unseen until it is known whether the alert above it shows, so it never moves down */}
      <div className={removed.isPending ? "invisible" : undefined}>
        <Section variant="bare">
          {list.isError && !list.data ? (
            <QueryError error={list.error} retry={() => list.refetch()} className="" />
          ) : (
            <DataGrid
              id="cloudflare-workers"
              label={t("cf.workers")}
              columns={columns}
              rows={rows}
              loading={list.isPending}
              paging={list}
              rowKey={workerKey}
              onOpen={setOpen}
              rowActions={actions}
              toolbar={
                <>
                  <Input
                    type="search"
                    size="sm"
                    value={text}
                    onChange={(e) => setText(e.target.value)}
                    aria-label={t("cf.search")}
                    placeholder={t("cf.search")}
                    className="w-48"
                  />
                  <Choice
                    label={t("cf.export")}
                    size="sm"
                    value={state}
                    options={[
                      { value: "", label: t("cf.any_state") },
                      ...STATES.map((s) => ({ value: s, label: t(`cf.state_${s}`) })),
                    ]}
                    onChange={setState}
                  />
                  {c.mint && (
                    <Button size="sm" variant="outline" onClick={() => setTail(true)}>
                      {t("cf.tail_worker")}
                    </Button>
                  )}
                </>
              }
              empty={
                q || state ? (
                  <EmptyState
                    variant="no-results"
                    title={t("cf.no_match")}
                    action={
                      <Button
                        variant="outline"
                        onClick={() => {
                          setText("");
                          setState("");
                        }}
                      >
                        {t("cf.clear_filters")}
                      </Button>
                    }
                  />
                ) : (
                  <EmptyState title={t("cf.no_workers")} />
                )
              }
            />
          )}
        </Section>
      </div>
      <WorkerSheet w={open} onClose={() => setOpen(null)} />
      <TailDialog c={c} open={tail} onOpenChange={setTail} />
    </>
  );
}

/** Where one signal of a Worker goes: Ket's destinations by name, others counted. */
function Signal({ s }: { s: Worker["traces"] }) {
  const own = s?.destinations ?? [];
  const other = s?.other_destinations ?? [];
  if (!s?.enabled) return <span className="text-muted-foreground">{t("cf.off")}</span>;
  if (own.length === 0)
    return (
      <span className="text-muted-foreground" title={other.join(", ")}>
        {other.length ? t("cf.elsewhere") : t("cf.cloudflare_only")}
      </span>
    );
  return (
    <span
      className="block max-w-56 truncate max-lg:max-w-28 font-mono text-mono"
      title={own.join(", ")}
    >
      {own.join(", ")}
    </span>
  );
}

function WorkerSheet({ w, onClose }: { w: Worker | null; onClose: () => void }) {
  const [last, setLast] = useState(w);
  if (w && w !== last) setLast(w);
  const [format, setFormat] = useState<Format>("toml");
  const pct = (n: number | null | undefined) =>
    n == null ? "—" : `${formatNumber(Math.round(n * 10_000) / 100)}%`;
  return (
    <Sheet open={!!w} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle className="break-all font-mono">{last?.script}</SheetTitle>
        </SheetHeader>
        {last && (
          <SheetBody className="flex flex-col gap-6">
            <Facts
              items={[
                [t("cf.export"), <WorkerState key="s" state={last.state} />],
                ...(last.removed_at
                  ? [
                      [t("cf.removed_at"), <Ago key="r" at={last.removed_at} />] as [
                        string,
                        React.ReactNode,
                      ],
                    ]
                  : []),
                [t("cf.deployed"), <Ago key="d" at={last.deployed_at} />],
                [t("cf.deployed_from"), last.deployed_from ?? "—"],
                [t("cf.account"), last.account_id, true],
              ]}
            />
            {(["traces", "logs"] as const).map((s) => (
              <Section key={s} title={t(`cf.signal_${s}`)}>
                <Facts
                  items={[
                    [t("cf.sends_to"), (last[s]?.destinations ?? []).join(", ") || "—"],
                    ...(last[s]?.other_destinations?.length
                      ? [
                          [t("cf.also_to"), last[s]?.other_destinations?.join(", ")] as [
                            string,
                            string,
                          ],
                        ]
                      : []),
                    [t("cf.sampling"), pct(last[s]?.head_sampling_rate)],
                    [t("cf.persist"), t(last[s]?.persist ? "cf.on" : "cf.off")],
                  ]}
                />
              </Section>
            ))}
            {(last.diff_toml || last.diff_jsonc) && (
              <Section
                title={t("cf.wrangler_change")}
                variant="bare"
                actions={<FormatSwitch format={format} onChange={setFormat} />}
              >
                <WranglerLines
                  script={last.script ?? ""}
                  diff={format === "toml" ? last.diff_toml : last.diff_jsonc}
                />
              </Section>
            )}
          </SheetBody>
        )}
      </SheetPopup>
    </Sheet>
  );
}

/** A Tail Worker: uploaded and attached through the connection, or its code and commands to run by hand. */
function TailDialog({
  c,
  open,
  onOpenChange,
}: {
  c: CfContext;
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("cf.tail_worker")}</DialogTitle>
        </DialogHeader>
        {open && <TailForm c={c} onDone={() => onOpenChange(false)} />}
      </DialogPopup>
    </Dialog>
  );
}

function TailForm({ c, onDone }: { c: CfContext; onDone: () => void }) {
  const [names, setNames] = useState("");
  const [byKet, setByKet] = useState(c.admin && c.install ? "ket" : "hand");
  const [account, setAccount] = useState(c.conn?.accounts[0]?.id ?? "");
  const create = useOpMutation<Out<"cloudflare_tail.create">>("cloudflare_tail.create");
  const workers = names
    .split(/[\s,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
  const over = byKet === "ket" ? workers.length - 50 : 0;
  const r = create.data;
  if (r)
    return (
      <>
        <DialogPanel className="flex min-h-72 flex-col gap-4">
          {r.destination?.token && (
            <Field>
              <FieldLabel>{t("cf.key")}</FieldLabel>
              <span className="min-w-0 [overflow-wrap:anywhere]">
                <CopyValue value={r.destination.token} label={t("cf.key")} />
              </span>
              <FieldDescription>{t("cf.shown_once")}</FieldDescription>
            </Field>
          )}
          {(r.workers?.length ?? 0) > 0 && (
            <ul className="flex flex-col rounded-xl border">
              {r.workers?.map((w) => (
                <li key={workerKey(w)} className="flex flex-col px-3 py-2 not-last:border-b">
                  <span className="flex items-center gap-2 font-mono text-mono">
                    <RunState
                      run={w.ok ? { state: "done" } : { state: "failed", error: w.error ?? "" }}
                    />
                    <span className="truncate">{w.script}</span>
                  </span>
                  {!w.ok && (
                    <span className="text-destructive-foreground text-meta">{w.error}</span>
                  )}
                </li>
              ))}
            </ul>
          )}
          {byKet === "hand" && (
            <>
              <CodeBlock label="worker.js" text={r.guide?.worker_js ?? ""} />
              <CodeBlock label="wrangler.toml" text={r.guide?.wrangler_toml ?? ""} />
              <CodeBlock label={t("cf.commands")} text={(r.guide?.commands ?? []).join("\n")} />
            </>
          )}
          <Field>
            <FieldLabel>{t("cf.tail_consumers")}</FieldLabel>
            <CodeBlock label={t("cf.tail_consumers")} text={r.guide?.consumer_toml ?? ""} />
          </Field>
          {r.guide?.notes?.map((n) => (
            <p key={n} className="text-meta text-muted-foreground">
              {n}
            </p>
          ))}
        </DialogPanel>
        <DialogFooter>
          <Button type="button" onClick={onDone}>
            {t("cf.done")}
          </Button>
        </DialogFooter>
      </>
    );
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        create.mutate({
          env_id: c.env.id,
          ...(byKet === "ket"
            ? {
                integration: c.install?.id,
                workers,
                ...((c.conn?.accounts.length ?? 0) > 1 ? { account_id: account } : {}),
              }
            : {}),
        });
      }}
    >
      <DialogPanel className="flex min-h-72 flex-col gap-4">
        <Field>
          <FieldLabel>{t("cf.tail_how")}</FieldLabel>
          <Choice
            label={t("cf.tail_how")}
            value={byKet}
            options={[
              ...(c.admin && c.install ? [{ value: "ket", label: t("cf.tail_by_ket") }] : []),
              { value: "hand", label: t("cf.tail_by_hand") },
            ]}
            onChange={setByKet}
          />
        </Field>
        {byKet === "ket" && c.conn && (
          <AccountChoice conn={c.conn} value={account} onChange={setAccount} />
        )}
        {byKet === "ket" && (
          <Field>
            <FieldLabel>{t("cf.workers")}</FieldLabel>
            <Input
              value={names}
              aria-invalid={over > 0 || undefined}
              onChange={(e) => setNames(e.target.value)}
              placeholder="shop-api, shop-cron"
              className="font-mono"
            />
            <FieldDescription
              role="status"
              className={over > 0 ? "text-destructive-foreground" : undefined}
            >
              {over > 0
                ? t("cf.tail_too_many", { n: formatNumber(over) })
                : t("cf.tail_workers_hint")}
            </FieldDescription>
          </Field>
        )}
        <p className="text-meta text-muted-foreground">{t("cf.tail_plan")}</p>
        {create.error && <ErrorFix error={create.error} />}
      </DialogPanel>
      <DialogFooter>
        <Button type="button" variant="outline" onClick={onDone}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={create.isPending} disabled={over > 0}>
          {t("cf.create")}
        </Button>
      </DialogFooter>
    </form>
  );
}
