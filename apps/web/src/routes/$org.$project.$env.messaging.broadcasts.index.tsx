// Broadcasts (22 §27, #421): the list (status, audience, channels, variants, next or last run, delivered, click rate,
// goal rate); New broadcast asks only for a name and opens the composer. Audience lists are the second tab.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Ban, Copy, Plus, Send } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { useLists } from "@/components/marketing/broadcast-audience";
import { listTabs } from "@/components/marketing/broadcast-composer";
import {
  derivedKey,
  label,
  NameKeyFields,
  useCohorts,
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
import { blockOf, defaultBlock, partKind, RUN_TONE, ratePct } from "@/lib/broadcasts";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type Broadcast, KEY_RE, STATUS_TONE } from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/broadcasts/")({
  head: () => ({ meta: [{ title: `${t("mk.broadcasts")} · Ket` }] }),
  component: BroadcastsPage,
});

type RunStats = { delivered: number; click_rate: number; goal_rate?: number };
type Row = Broadcast & {
  run: (Broadcast["run"] & { run_id?: string | null; stats?: RunStats }) | null;
};

function BroadcastsPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write");
  const q = useOpPages<{ broadcasts: Row[]; next: string | null }>("broadcasts.list", {
    env_id: env.id,
    limit: 100,
    stats: true,
  });
  const cohorts = useCohorts();
  const lists = useLists();
  const [creating, setCreating] = useState(false);
  const [cancelling, setCancelling] = useState<Broadcast | null>(null);
  const cancel = useSave(
    "broadcasts.cancel",
    () => setCancelling(null),
    t("mk.broadcast_cancelled"),
  );
  const duplicate = useSave<Broadcast>(
    "broadcasts.duplicate",
    (b) => open(b.key),
    t("bc.duplicated"),
  );
  if (!can(project, "messaging:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.broadcasts);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const open = (key: string) =>
    navigate({
      to: "/$org/$project/$env/messaging/broadcasts/$broadcastId",
      params: { org: org.slug, project: project.slug, env: env.slug, broadcastId: key },
    });
  const nameOf = (kind: string, id: string) =>
    kind === "cohort"
      ? (cohorts.find((c) => c.id === id)?.name ?? id)
      : kind === "list"
        ? (lists.data?.audience_lists.find((l) => l.id === id)?.name ?? id)
        : t("bc.part_filter");

  const columns: Column<Row>[] = [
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
      cell: (b) =>
        b.run &&
        b.run.state !== "completed" &&
        RUN_TONE[b.run.state] &&
        b.status === "live" &&
        b.run.run_id ? (
          <StatusBadge tone={RUN_TONE[b.run.state]} label={label("run", b.run.state)} />
        ) : (
          <StatusBadge tone={STATUS_TONE[b.status]} label={label("status", b.status)} />
        ),
    },
    {
      id: "audience",
      header: t("bc.audience"),
      title: (b) => audienceText(b, nameOf),
      className: "max-w-48",
      cell: (b) => <span className="truncate">{audienceText(b, nameOf)}</span>,
    },
    {
      id: "channels",
      header: t("bc.channels"),
      hideable: true,
      defaultHidden: true,
      className: "max-w-32",
      cell: (b) => (
        <span className="truncate">
          {blockOf(b)
            .channels.map((c) => label("channel", c.channel))
            .join(", ")}
        </span>
      ),
    },
    {
      id: "variants",
      header: t("bc.variants"),
      numeric: true,
      hideable: true,
      defaultHidden: true,
      cell: (b) => blockOf(b).variants.length,
    },
    {
      id: "run",
      header: t("bc.next_or_last"),
      cell: (b) =>
        b.next_run_at ? (
          <span className="flex min-w-0 flex-col">
            <span className="whitespace-nowrap tabular-nums">{shortDateTime(b.next_run_at)}</span>
            <span className="truncate text-meta text-muted-foreground">
              {b.recurrence
                ? t(`mk.repeat_${repeatKey(b.recurrence)}` as MessageKey)
                : t("bc.next_run")}
            </span>
          </span>
        ) : b.run ? (
          <span className="flex min-w-0 flex-col">
            <span className="tabular-nums">{t("bc.run_n", { n: b.run.run ?? 1 })}</span>
            <span className="text-meta text-muted-foreground">
              <Ago iso={b.run.started_at} />
            </span>
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "delivered",
      header: t("bc.delivered"),
      numeric: true,
      cell: (b) => (b.run?.stats ? formatNumber(b.run.stats.delivered) : "—"),
    },
    {
      id: "click_rate",
      header: t("bc.click_rate"),
      numeric: true,
      cell: (b) => (b.run?.stats ? ratePct(b.run.stats.click_rate) : "—"),
    },
    {
      id: "goal_rate",
      header: t("bc.goal_rate"),
      numeric: true,
      hideable: true,
      cell: (b) => (b.run?.stats?.goal_rate != null ? ratePct(b.run.stats.goal_rate) : "—"),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.broadcasts")}
        tabs={listTabs(base)}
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
          id="bc-broadcasts"
          lines={2}
          label={t("mk.broadcasts")}
          columns={columns}
          rows={rows}
          rowKey={(b) => b.id}
          rowActions={
            write
              ? (b) => [
                  {
                    id: "duplicate",
                    label: t("bc.duplicate"),
                    icon: <Copy aria-hidden />,
                    onSelect: () =>
                      duplicate.mutate({ env_id: env.id, id: b.id, key: copyKey(b.key) }),
                  },
                  (b.next_run_at || b.run?.state === "planning") && {
                    id: "cancel",
                    label: t("mk.cancel_broadcast"),
                    icon: <Ban aria-hidden />,
                    destructive: true,
                    confirm: "dialog",
                    onSelect: () => setCancelling(b),
                  },
                ]
              : undefined
          }
          rowActionsLabel={(b) => t("mk.actions_of", { name: b.name })}
          loading={q.isPending}
          onOpen={(b) => open(b.key)}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<Send aria-hidden />}
              title={t("bc.empty")}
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
        <CreateBroadcast onClose={() => setCreating(false)} onCreated={(b) => open(b.key)} />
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

// "Dec 10, 9:00 AM": the year only when it is not this one
const shortDateTime = (iso: string) => {
  const d = new Date(iso);
  return d.toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    ...(d.getFullYear() !== new Date().getFullYear() ? { year: "numeric" } : {}),
    hour: "numeric",
    minute: "2-digit",
  });
};

const repeatKey = (rrule: string) => {
  const m = /FREQ=(DAILY|WEEKLY|MONTHLY)/i.exec(rrule);
  return m ? m[1].toLowerCase() : "none";
};

/** A free key for a copy: `<key>-copy`, cut to the key length. */
const copyKey = (key: string) => `${key.slice(0, 58)}-copy`;

/** "Trial users, Webinar list − Lapsed customers" from the include and exclude parts. */
function audienceText(b: Broadcast, nameOf: (kind: string, id: string) => string): string {
  const a = blockOf(b).audience;
  const name = (p: (typeof a.include)[number]) => {
    const k = partKind(p);
    return nameOf(k, "cohort" in p ? p.cohort : "list" in p ? p.list : "");
  };
  if (a.include.length === 0) return "—";
  const inc = a.include.map(name).join(a.match === "all" ? " ∩ " : ", ");
  return a.exclude.length ? `${inc} − ${a.exclude.map(name).join(", ")}` : inc;
}

function CreateBroadcast({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (b: Broadcast) => void;
}) {
  const { env } = useScope();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [touched, setTouched] = useState(false);
  const create = useSave<Broadcast>("broadcasts.create", onCreated, t("mk.broadcast_created"));
  const k = derivedKey(name, key, touched);
  const ok = name.trim() !== "" && KEY_RE.test(k);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok)
              create.mutate({
                env_id: env.id,
                key: k,
                name: name.trim(),
                broadcast: defaultBlock(),
              });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_broadcast")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <NameKeyFields
              name={name}
              setName={setName}
              keyValue={key}
              setKey={setKey}
              touched={touched}
              setTouched={setTouched}
            />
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
