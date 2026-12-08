// Broadcasts (08 `/messaging/broadcasts`, 05 §11.7): one-off and recurring sends of a template to a cohort. Create
// takes the cohort, template and channel; Schedule shows the audience size and ETA (a dry run) before it publishes,
// with a first run time and an optional repeat (an rrule); a planned run can be cancelled from the row menu.
import { createFileRoute } from "@tanstack/react-router";
import { Plus, Send } from "lucide-react";
import { type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import {
  CohortName,
  CohortPicker,
  derivedKey,
  F,
  label,
  NameKeyFields,
  RowMenu,
  TemplatePicker,
  useScope,
} from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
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
import { Input } from "@/components/ui/input";
import { MenuItem, MenuSeparator } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import {
  type Broadcast,
  CHANNELS,
  type Channel,
  type Estimate,
  formatMs,
  KEY_RE,
  STATUS_TONE,
  type Topic,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/broadcasts")({
  head: () => ({ meta: [{ title: `${t("mk.broadcasts")} · Ket` }] }),
  component: BroadcastsPage,
});

/** The send node of a broadcast's draft (the shortcut graph: one send then exit). */
export const sendNode = (b: Broadcast) =>
  Object.values(b.draft?.nodes ?? {}).find((n) => n.type === "send") as
    | { template?: string; channel?: string; topic?: string }
    | undefined;

export const REPEATS = ["none", "daily", "weekly", "monthly"] as const;
export type Repeat = (typeof REPEATS)[number];

/** The rrule of a repeat choice. */
export const rruleOf = (r: Repeat) => (r === "none" ? undefined : `rrule:FREQ=${r.toUpperCase()}`);

/** A repeat choice back from an rrule (anything else shows as written). */
export function repeatOf(rrule: string | null): string {
  if (!rrule) return t("mk.repeat_none");
  const m = /^rrule:FREQ=(DAILY|WEEKLY|MONTHLY)$/i.exec(rrule);
  return m ? t(`mk.repeat_${m[1].toLowerCase() as "daily"}`) : rrule;
}

function BroadcastsPage() {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const send = can(project, "messaging:send");
  const q = useOpPages<{ broadcasts: Broadcast[]; next: string | null }>("broadcasts.list", {
    env_id: env.id,
    limit: 100,
  });
  const [creating, setCreating] = useState(false);
  const [scheduling, setScheduling] = useState<Broadcast | null>(null);
  const [cancelling, setCancelling] = useState<Broadcast | null>(null);
  const cancel = useSave(
    "broadcasts.cancel",
    () => setCancelling(null),
    t("mk.broadcast_cancelled"),
  );
  if (!can(project, "messaging:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.broadcasts);

  const columns: Column<Broadcast>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (b) => b.name,
      cell: (b) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{b.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{b.key}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (b) => <StatusBadge tone={STATUS_TONE[b.status]} label={label("status", b.status)} />,
    },
    { id: "cohort", header: t("mk.cohort"), cell: (b) => <CohortName id={b.cohort} /> },
    {
      id: "template",
      header: t("mk.template"),
      hideable: true,
      cell: (b) => (
        <span className="truncate font-mono text-meta">{sendNode(b)?.template ?? "—"}</span>
      ),
    },
    {
      id: "schedule",
      header: t("mk.schedule"),
      cell: (b) =>
        b.next_run_at ? (
          <span className="flex min-w-0 flex-col">
            <span className="whitespace-nowrap tabular-nums">{formatDateTime(b.next_run_at)}</span>
            {b.recurrence && (
              <span className="truncate text-meta text-muted-foreground">
                {repeatOf(b.recurrence)}
              </span>
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">
            {b.recurrence ? repeatOf(b.recurrence) : "—"}
          </span>
        ),
    },
    {
      id: "last",
      header: t("mk.last_run"),
      hideable: true,
      cell: (b) =>
        b.run ? (
          <span className="flex min-w-0 flex-col">
            <span className="tabular-nums">
              {t("mk.run_planned_n", { n: formatNumber(b.run.planned) })}
            </span>
            <span className="text-meta text-muted-foreground">
              {label("run", b.run.state)} · <Ago iso={b.run.started_at} />
            </span>
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (b) =>
        (send || write) && (
          <RowMenu label={t("mk.actions_of", { name: b.name })}>
            {send && b.status !== "archived" && (
              <MenuItem onClick={() => setScheduling(b)}>
                {b.next_run_at ? t("mk.reschedule") : t("mk.schedule_send")}
              </MenuItem>
            )}
            {write && (b.next_run_at || b.run?.state === "planning") && (
              <>
                <MenuSeparator />
                <MenuItem variant="destructive" onClick={() => setCancelling(b)}>
                  {t("mk.cancel_broadcast")}
                </MenuItem>
              </>
            )}
          </RowMenu>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.broadcasts")}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("mk.new_broadcast")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-broadcasts"
          lines={2}
          label={t("mk.broadcasts")}
          columns={columns}
          rows={rows}
          rowKey={(b) => b.id}
          loading={q.isPending}
          onOpen={send ? setScheduling : undefined}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<Send aria-hidden />}
              title={t("mk.broadcasts_empty")}
              action={
                write && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("mk.new_broadcast")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {creating && (
        <CreateBroadcast
          onClose={() => setCreating(false)}
          onCreated={(b) => {
            setCreating(false);
            if (send) setScheduling(b);
          }}
        />
      )}
      {scheduling && (
        <ScheduleDialog
          key={scheduling.id}
          broadcast={scheduling}
          onClose={() => setScheduling(null)}
        />
      )}
      <ConfirmDialog
        open={!!cancelling}
        onOpenChange={(o) => !o && setCancelling(null)}
        destructive
        title={t("mk.cancel_broadcast_title", { name: cancelling?.name ?? "" })}
        description={t("mk.cancel_broadcast_body")}
        confirmLabel={t("mk.cancel_broadcast")}
        pending={cancel.isPending}
        onConfirm={() => cancelling && cancel.mutate({ env_id: env.id, id: cancelling.id })}
      />
    </Page>
  );
}

function CreateBroadcast({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (b: Broadcast) => void;
}) {
  const { project, env } = useScope();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [touched, setTouched] = useState(false);
  const [cohort, setCohort] = useState<string | null>(null);
  const [channel, setChannel] = useState<Channel>("email");
  const [template, setTemplate] = useState<string | null>(null);
  const [topic, setTopic] = useState("");
  const topics = useOpQuery<{ topics: Topic[] }>("topics.list", {
    project_id: project.id,
    limit: 200,
  });
  const create = useSave<Broadcast>("broadcasts.create", onCreated, t("mk.broadcast_created"));
  const k = derivedKey(name, key, touched);
  const ok = name.trim() !== "" && KEY_RE.test(k) && !!cohort && !!template;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            create.mutate({
              env_id: env.id,
              key: k,
              name: name.trim(),
              cohort,
              template,
              channel,
              ...(topic ? { topic } : {}),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_broadcast")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-4 sm:grid-cols-2">
            <div className="flex flex-col gap-4 sm:col-span-2">
              <NameKeyFields
                name={name}
                setName={setName}
                keyValue={key}
                setKey={setKey}
                touched={touched}
                setTouched={setTouched}
              />
            </div>
            <F label={t("mk.cohort")} wide>
              <CohortPicker value={cohort} onChange={setCohort} />
            </F>
            <F label={t("mk.channel")}>
              <Choice
                label={t("mk.channel")}
                className="w-full"
                value={channel}
                onChange={(v) => {
                  setChannel(v as Channel);
                  setTemplate(null);
                }}
                options={CHANNELS.map((c) => ({ value: c, label: label("channel", c) }))}
              />
            </F>
            <F label={t("mk.template")}>
              <TemplatePicker value={template} onChange={setTemplate} channel={channel} />
            </F>
            <F label={t("mk.topic")} wide>
              <Choice
                label={t("mk.topic")}
                className="w-full"
                value={topic}
                onChange={setTopic}
                options={[
                  { value: "", label: t("mk.no_topic") },
                  ...(topics.data?.topics ?? []).map((tp) => ({ value: tp.key, label: tp.name })),
                ]}
              />
            </F>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("mk.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

/** `datetime-local` value of an ISO time in the browser's zone. */
const localInput = (iso: string | null) => {
  if (!iso) return "";
  const d = new Date(iso);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};

function ScheduleDialog({ broadcast: b, onClose }: { broadcast: Broadcast; onClose: () => void }) {
  const { env } = useScope();
  const [at, setAt] = useState(localInput(b.at));
  const [repeat, setRepeat] = useState<Repeat>(
    (REPEATS.find((r) => rruleOf(r) === b.recurrence) ?? "none") as Repeat,
  );
  const input = {
    env_id: env.id,
    id: b.id,
    ...(at ? { at: new Date(at).toISOString() } : {}),
    ...(rruleOf(repeat) ? { recurrence: rruleOf(repeat) } : {}),
  };
  // the dry run: audience size, a sample and the ETA; nothing is published
  const dry = useOpQuery<{ estimate: Estimate; eta_seconds: number | null }>(
    "broadcasts.schedule",
    { ...input, dry_run: true },
    { staleTime: 30_000, retry: false },
  );
  const schedule = useSave("broadcasts.schedule", onClose, t("mk.broadcast_scheduled"));
  const e = dry.data?.estimate;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(ev) => {
            ev.preventDefault();
            schedule.mutate(input);
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.schedule_title", { name: b.name })}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-4 sm:grid-cols-2">
            <F label={t("mk.first_run")} hint={t("mk.first_run_hint")}>
              <Input type="datetime-local" value={at} onChange={(ev) => setAt(ev.target.value)} />
            </F>
            <F label={t("mk.repeat")}>
              <Choice
                label={t("mk.repeat")}
                className="w-full"
                value={repeat}
                onChange={(v) => setRepeat(v as Repeat)}
                options={REPEATS.map((r) => ({ value: r, label: t(`mk.repeat_${r}`) }))}
              />
            </F>
            <div
              className="grid grid-cols-2 gap-3 rounded-lg border p-3 sm:col-span-2"
              aria-live="polite"
            >
              <Fact label={t("mk.audience")}>
                {dry.isPending ? (
                  <Skeleton className="h-5 w-16" />
                ) : e?.audience != null ? (
                  formatNumber(e.audience)
                ) : (
                  "—"
                )}
              </Fact>
              <Fact label={t("mk.eta")}>
                {dry.isPending ? (
                  <Skeleton className="h-5 w-16" />
                ) : dry.data?.eta_seconds != null ? (
                  (formatMs(dry.data.eta_seconds * 1000) ?? "—")
                ) : (
                  "—"
                )}
              </Fact>
              {dry.isError && (
                <p className="col-span-2 text-meta text-destructive-foreground">
                  {dry.error.message}
                </p>
              )}
            </div>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={dry.isError} loading={schedule.isPending}>
              {at ? t("mk.schedule_send") : t("mk.send_now")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function Fact({ label: l, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5">
      <span className="text-meta text-muted-foreground">{l}</span>
      <span className="font-medium text-body tabular-nums">{children}</span>
    </div>
  );
}
