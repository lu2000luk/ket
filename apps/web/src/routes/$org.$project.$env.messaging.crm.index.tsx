// CRM sync (08 `/messaging/crm`, 05 §11.9, R-30): cohort syncs to HubSpot, Salesforce, Intercom, Twenty or a webhook
// (cohort, membership, schedule, last run) and the destinations they write to, with a connection test.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Contact, Pencil, Play, Plus, RefreshCcw, Trash2 } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, SearchTabs } from "@/components/detail";
import {
  DestinationLabel,
  DestinationSheet,
  NewDestinationDialog,
  resultLine,
  SyncStatus,
  useDestinations,
} from "@/components/marketing/crm";
import { CohortName, CohortPicker, F, label, useScope } from "@/components/marketing/shared";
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
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  type AudienceSync,
  CRM_MODES,
  SCHEDULES,
  type Schedule,
  type SyncDestination,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/crm/")({
  head: () => ({ meta: [{ title: `${t("mk.crm_sync")} · Ket` }] }),
  validateSearch: (s: Record<string, unknown>): { tab?: "destinations" } =>
    s.tab === "destinations" ? { tab: "destinations" } : {},
  component: CrmPage,
});

function CrmPage() {
  const { project } = useScope();
  const { tab } = Route.useSearch();
  const sync = can(project, "audiences:sync");
  const admin = can(project, "messaging:admin");
  const [creating, setCreating] = useState(false);
  if (!can(project, "messaging:read")) return <NoAccess />;
  const canCreate = tab === "destinations" ? admin : sync;
  return (
    <Page>
      <PageHeader
        title={t("mk.crm_sync")}
        actions={
          canCreate && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {tab === "destinations" ? t("mk.add_destination") : t("mk.new_sync")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <SearchTabs
        label={t("mk.crm_sync")}
        tabs={[
          { label: t("mk.syncs"), search: {}, active: !tab },
          {
            label: t("mk.destinations"),
            search: { tab: "destinations" },
            active: tab === "destinations",
          },
        ]}
      />
      {tab === "destinations" ? (
        <Destinations creating={creating} setCreating={setCreating} />
      ) : (
        <Syncs creating={creating} setCreating={setCreating} />
      )}
    </Page>
  );
}

function Syncs({
  creating,
  setCreating,
}: {
  creating: boolean;
  setCreating: (v: boolean) => void;
}) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const sync = can(project, "audiences:sync");
  const dests = useDestinations();
  const q = useOpPages<{ syncs: AudienceSync[]; next: string | null }>("audiences.list_syncs", {
    env_id: env.id,
    limit: 100,
  });
  const run = useSave("audiences.run_sync", undefined, t("mk.sync_queued"));
  const rows = q.data?.pages.flatMap((p) => p.syncs);
  const dest = (id: string) => dests.data?.destinations.find((d) => d.id === id);
  const open = (s: AudienceSync) =>
    navigate({
      to: "/$org/$project/$env/messaging/crm/$syncId",
      params: { org: org.slug, project: project.slug, env: env.slug, syncId: s.id },
    });
  const columns: Column<AudienceSync>[] = [
    {
      id: "cohort",
      header: t("mk.cohort"),
      cell: (s) => (
        <span className="font-medium">
          <CohortName id={s.cohort_id} />
        </span>
      ),
    },
    {
      id: "dest",
      header: t("mk.destination"),
      cell: (s) => <DestinationLabel d={dest(s.destination_id)} />,
    },
    {
      id: "membership",
      header: t("mk.membership"),
      hideable: true,
      cell: (s) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{s.membership.name}</span>
          <span className="text-meta text-muted-foreground">
            {label("mode", s.membership.mode)}
          </span>
        </span>
      ),
    },
    {
      id: "schedule",
      header: t("mk.schedule"),
      hideable: true,
      cell: (s) => label("sched", s.schedule),
    },
    { id: "status", header: t("mk.status"), cell: (s) => <SyncStatus sync={s} /> },
    {
      id: "last",
      header: t("mk.last_run"),
      cell: (s) =>
        s.last_synced_at ? (
          <span className="flex min-w-0 flex-col">
            <Ago iso={s.last_synced_at} />
            <span className="truncate text-meta text-muted-foreground tabular-nums">
              {resultLine(s.last_result)}
            </span>
          </span>
        ) : (
          <span className="text-muted-foreground">{t("mk.never")}</span>
        ),
    },
  ];
  return (
    <>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-syncs"
          lines={2}
          label={t("mk.syncs")}
          columns={columns}
          rows={rows}
          rowKey={(s) => s.id}
          rowActions={
            sync
              ? (s) => [
                  {
                    id: "run",
                    label: t("mk.run_now"),
                    icon: <Play aria-hidden />,
                    disabled: s.status === "paused",
                    onSelect: () => run.mutate({ env_id: env.id, id: s.id }),
                  },
                ]
              : undefined
          }
          rowActionsLabel={(s) => t("mk.actions_of", { name: s.membership.name })}
          loading={q.isPending}
          onOpen={open}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<RefreshCcw aria-hidden />}
              title={t("mk.syncs_empty")}
              action={
                sync && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("mk.new_sync")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {creating && (
        <NewSync
          destinations={dests.data?.destinations ?? []}
          onClose={() => setCreating(false)}
          onCreated={open}
        />
      )}
    </>
  );
}

function NewSync({
  destinations,
  onClose,
  onCreated,
}: {
  destinations: SyncDestination[];
  onClose: () => void;
  onCreated: (s: AudienceSync) => void;
}) {
  const { env } = useScope();
  const [cohort, setCohort] = useState<string | null>(null);
  const [dest, setDest] = useState(destinations[0]?.id ?? "");
  const d = destinations.find((x) => x.id === dest);
  const modes = d ? CRM_MODES[d.kind] : [];
  const [mode, setMode] = useState<string>("");
  const [name, setName] = useState("");
  const [schedule, setSchedule] = useState<Schedule>("every_1h");
  const create = useSave<AudienceSync>("audiences.create_sync", onCreated, t("mk.sync_created"));
  const m = modes.includes(mode as never) ? mode : (modes[0] ?? "");
  const ok = !!cohort && !!d && name.trim() !== "";
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            create.mutate({
              env_id: env.id,
              cohort_id: cohort,
              destination_id: dest,
              membership: { mode: m, name: name.trim() },
              schedule,
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_sync")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-4 sm:grid-cols-2">
            <F label={t("mk.cohort")} wide>
              <CohortPicker value={cohort} onChange={setCohort} />
            </F>
            <F label={t("mk.destination")} wide>
              {destinations.length ? (
                <Choice
                  label={t("mk.destination")}
                  className="w-full"
                  value={dest}
                  onChange={setDest}
                  options={destinations.map((x) => ({ value: x.id, label: x.name }))}
                />
              ) : (
                <p className="text-body text-muted-foreground">{t("mk.no_destinations")}</p>
              )}
            </F>
            <F label={t("mk.membership_mode")}>
              <Choice
                label={t("mk.membership_mode")}
                className="w-full"
                value={m}
                onChange={setMode}
                options={modes.map((x) => ({ value: x, label: label("mode", x) }))}
              />
            </F>
            <F label={label("mode_name", m)}>
              <Input
                value={name}
                required
                placeholder={m === "property" ? "ket_trial" : "Ket trial users"}
                onChange={(e) => setName(e.target.value)}
              />
            </F>
            <F label={t("mk.schedule")} wide>
              <Choice
                label={t("mk.schedule")}
                className="w-full"
                value={schedule}
                onChange={(v) => setSchedule(v as Schedule)}
                options={SCHEDULES.map((s) => ({ value: s, label: label("sched", s) }))}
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

function Destinations({
  creating,
  setCreating,
}: {
  creating: boolean;
  setCreating: (v: boolean) => void;
}) {
  const { project, env } = useScope();
  const admin = can(project, "messaging:admin");
  const q = useOpPages<{ destinations: SyncDestination[]; next: string | null }>(
    "sync_destinations.list",
    {
      env_id: env.id,
      limit: 100,
    },
  );
  const [open, setOpen] = useState<SyncDestination | null>(null);
  const [removing, setRemoving] = useState<SyncDestination | null>(null);
  const remove = useSave(
    "sync_destinations.remove",
    () => setRemoving(null),
    t("mk.destination_removed"),
  );
  const rows = q.data?.pages.flatMap((p) => p.destinations);
  const columns: Column<SyncDestination>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (d) => d.name,
      cell: (d) => <DestinationLabel d={d} />,
    },
    { id: "kind", header: t("mk.crm"), cell: (d) => label("crm", d.kind) },
    {
      id: "status",
      header: t("mk.status"),
      cell: (d) =>
        d.verified_at ? (
          <StatusBadge tone="success" label={t("mk.verified")} />
        ) : (
          <StatusBadge tone="neutral" label={t("mk.unverified")} />
        ),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (d) => <Ago iso={d.updated_at} />,
    },
  ];
  return (
    <>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-destinations"
          label={t("mk.destinations")}
          columns={columns}
          rows={rows}
          rowKey={(d) => d.id}
          rowActions={
            admin
              ? (d) => [
                  {
                    id: "open",
                    label: t("mk.edit_and_test"),
                    icon: <Pencil aria-hidden />,
                    onSelect: () => setOpen(d),
                  },
                  {
                    id: "remove",
                    label: t("mk.remove"),
                    icon: <Trash2 aria-hidden />,
                    destructive: true,
                    confirm: "dialog",
                    onSelect: () => setRemoving(d),
                  },
                ]
              : undefined
          }
          rowActionsLabel={(d) => t("mk.actions_of", { name: d.name })}
          loading={q.isPending}
          onOpen={setOpen}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<Contact aria-hidden />}
              title={t("mk.destinations_empty")}
              action={
                admin && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("mk.add_destination")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {creating && <NewDestinationDialog onClose={() => setCreating(false)} />}
      {open && (
        <DestinationSheet
          key={open.id}
          destination={rows?.find((r) => r.id === open.id) ?? open}
          onClose={() => setOpen(null)}
        />
      )}
      <ConfirmDialog
        open={!!removing}
        onOpenChange={(o) => !o && setRemoving(null)}
        destructive
        title={t("mk.remove_destination", { name: removing?.name ?? "" })}
        description={t("mk.remove_destination_body")}
        confirmLabel={t("mk.remove")}
        pending={remove.isPending}
        onConfirm={() => removing && remove.mutate({ env_id: env.id, id: removing.id })}
      />
    </>
  );
}
