// One CRM sync (08 `/messaging/crm/$syncId`, 05 §11.9, R-30): its editor (cohort, membership mode and name, match key,
// what happens on exit, property mapping, schedule), a preview of what the next run would change, the last run's
// counts and errors, and the members Ket has written. Run now, pause/resume and delete act on it.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { ArrowRight, Plus, Trash2, X } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono } from "@/components/detail";
import { ErrorFix } from "@/components/error-fix";
import {
  DestinationLabel,
  resultLine,
  SyncStatus,
  useDestinations,
} from "@/components/marketing/crm";
import { CohortPicker, F, label, useCohorts, useScope } from "@/components/marketing/shared";
import { Page, PageHeader, Panel } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import {
  type AudienceSync,
  CRM_MODES,
  SCHEDULES,
  type Schedule,
  type SyncPreview,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/crm/$syncId")({
  component: SyncPage,
});

type Editable = Pick<
  AudienceSync,
  "cohort_id" | "membership" | "match_on" | "on_exit" | "properties" | "schedule"
>;
const editable = (s: AudienceSync): Editable => ({
  cohort_id: s.cohort_id,
  membership: s.membership,
  match_on: s.match_on,
  on_exit: s.on_exit,
  properties: s.properties,
  schedule: s.schedule,
});

function SyncPage() {
  const { org, project, env } = useScope();
  const { syncId: id } = Route.useParams();
  const navigate = useNavigate();
  const q = useOpQuery<AudienceSync>("audiences.get_sync", { env_id: env.id, id });
  const dests = useDestinations();
  const cohorts = useCohorts();
  const [deleting, setDeleting] = useState(false);
  const run = useSave("audiences.run_sync", undefined, t("mk.sync_queued"));
  const pause = useSave("audiences.pause_sync", undefined, t("mk.paused"));
  const resume = useSave("audiences.resume_sync", undefined, t("mk.resumed"));
  const del = useSave(
    "audiences.delete_sync",
    () =>
      navigate({
        to: "/$org/$project/$env/messaging/crm",
        params: { org: org.slug, project: project.slug, env: env.slug },
      }),
    t("mk.sync_deleted"),
  );
  if (!can(project, "messaging:read")) return <NoAccess />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const s = q.data;
  if (!s) return <PageSkeleton />;
  const write = can(project, "audiences:sync");
  const d = dests.data?.destinations.find((x) => x.id === s.destination_id);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  // the list names a sync by its cohort, so the page does too; the CRM field or list it writes is in the meta
  const name = cohorts.find((c) => c.id === s.cohort_id)?.name ?? s.membership.name;

  return (
    <Page>
      <PageHeader
        loading={dests.isPending}
        breadcrumb={[{ label: t("mk.crm_sync"), href: `${base}/messaging/crm` }, { label: name }]}
        title={name}
        meta={
          <>
            <span className="inline-flex items-center gap-1.5">
              <Mono copy={false}>{s.membership.name}</Mono>
              <ArrowRight aria-hidden className="size-3.5" />
              {dests.isPending ? <Skeleton className="h-3 w-24" /> : <DestinationLabel d={d} />}
            </span>
            <SyncStatus sync={s} />
            <span>
              {t("mk.last_run")} {s.last_synced_at ? <Ago iso={s.last_synced_at} /> : t("mk.never")}
            </span>
          </>
        }
        actions={
          write && (
            <>
              {s.status === "paused" ? (
                <Button variant="outline" onClick={() => resume.mutate({ env_id: env.id, id })}>
                  {t("mk.resume")}
                </Button>
              ) : (
                <Button variant="outline" onClick={() => pause.mutate({ env_id: env.id, id })}>
                  {t("mk.pause")}
                </Button>
              )}
              <Button
                disabled={s.status === "paused"}
                loading={run.isPending}
                onClick={() => run.mutate({ env_id: env.id, id })}
              >
                {t("mk.run_now")}
              </Button>
            </>
          )
        }
        overflow={
          write
            ? [
                {
                  id: "delete",
                  label: t("mk.delete_sync"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDeleting(true),
                },
              ]
            : undefined
        }
      />
      <div className="grid min-w-0 gap-6 xl:grid-cols-[minmax(0,1fr)_minmax(0,28rem)]">
        <SyncEditor key={s.updated_at} sync={s} kind={d?.kind} write={write} />
        <div className="flex min-w-0 flex-col gap-6">
          <Preview id={s.id} />
          <LastRun sync={s} />
        </div>
      </div>
      <Members id={s.id} />
      <ConfirmDialog
        open={deleting}
        onOpenChange={setDeleting}
        destructive
        title={t("mk.delete_sync_title", { name: s.membership.name })}
        description={t("mk.delete_sync_body")}
        confirmLabel={t("mk.delete_sync")}
        pending={del.isPending}
        onConfirm={() => del.mutate({ env_id: env.id, id })}
      />
    </Page>
  );
}

function SyncEditor({
  sync: s,
  kind,
  write,
}: {
  sync: AudienceSync;
  kind: keyof typeof CRM_MODES | undefined;
  write: boolean;
}) {
  const { env } = useScope();
  const [draft, setDraft] = useState<Editable>(editable(s));
  const save = useSave("audiences.update_sync", undefined, t("mk.saved"));
  const set = (p: Partial<Editable>) => setDraft({ ...draft, ...p });
  const dirty = JSON.stringify(draft) !== JSON.stringify(editable(s));
  const modes = kind ? CRM_MODES[kind] : [draft.membership.mode];
  const props = draft.properties;
  return (
    <Panel className="flex flex-col gap-5 p-5">
      <div className="grid gap-4 sm:grid-cols-2">
        <F label={t("mk.cohort")} wide>
          <CohortPicker value={draft.cohort_id} onChange={(v) => v && set({ cohort_id: v })} />
        </F>
        <F label={t("mk.membership_mode")}>
          <Choice
            label={t("mk.membership_mode")}
            className="w-full"
            value={draft.membership.mode}
            onChange={(v) =>
              set({
                membership: { ...draft.membership, mode: v as Editable["membership"]["mode"] },
              })
            }
            options={modes.map((m) => ({ value: m, label: label("mode", m) }))}
          />
        </F>
        <F label={label("mode_name", draft.membership.mode)}>
          <Input
            value={draft.membership.name}
            readOnly={!write}
            onChange={(e) => set({ membership: { ...draft.membership, name: e.target.value } })}
          />
        </F>
        <F label={t("mk.match_on")}>
          <Choice
            label={t("mk.match_on")}
            className="w-full"
            value={draft.match_on}
            onChange={(v) => set({ match_on: v as Editable["match_on"] })}
            options={["email", "app_user_id"].map((m) => ({ value: m, label: label("match", m) }))}
          />
        </F>
        <F label={t("mk.on_exit")}>
          <Choice
            label={t("mk.on_exit")}
            className="w-full"
            value={draft.on_exit}
            onChange={(v) => set({ on_exit: v as Editable["on_exit"] })}
            options={["unset", "delete", "keep"].map((m) => ({
              value: m,
              label: label("exit", m),
            }))}
          />
        </F>
        <F label={t("mk.schedule")} wide>
          <Choice
            label={t("mk.schedule")}
            className="w-full"
            value={draft.schedule}
            onChange={(v) => set({ schedule: v as Schedule })}
            options={SCHEDULES.map((x) => ({ value: x, label: label("sched", x) }))}
          />
        </F>
      </div>
      <fieldset className="flex flex-col gap-2">
        <legend className="mb-2 font-medium text-body">{t("mk.property_mapping")}</legend>
        {props.map((p, i) => (
          // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional
          <div key={i} className="flex items-center gap-2">
            <Input
              aria-label={t("mk.ket_property")}
              value={p.from}
              readOnly={!write}
              placeholder="plan"
              className="min-w-0 flex-1 font-mono"
              onChange={(e) =>
                set({
                  properties: props.map((x, j) => (j === i ? { ...x, from: e.target.value } : x)),
                })
              }
            />
            <ArrowRight aria-hidden className="size-4 shrink-0 text-muted-foreground" />
            <Input
              aria-label={t("mk.crm_property")}
              value={p.to}
              readOnly={!write}
              placeholder="ket_plan"
              className="min-w-0 flex-1 font-mono"
              onChange={(e) =>
                set({
                  properties: props.map((x, j) => (j === i ? { ...x, to: e.target.value } : x)),
                })
              }
            />
            {write && (
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("mk.remove_mapping", { from: p.from })}
                onClick={() => set({ properties: props.filter((_, j) => j !== i) })}
              >
                <X aria-hidden />
              </Button>
            )}
          </div>
        ))}
        {write && (
          <Button
            size="sm"
            variant="ghost"
            className="self-start"
            onClick={() => set({ properties: [...props, { from: "", to: "" }] })}
          >
            <Plus aria-hidden />
            {t("mk.add_mapping")}
          </Button>
        )}
      </fieldset>
      {write && (
        <div className="flex justify-end gap-2">
          {dirty && (
            <Button variant="ghost" onClick={() => setDraft(editable(s))}>
              {t("common.cancel")}
            </Button>
          )}
          <Button
            variant="outline"
            disabled={!dirty || draft.membership.name.trim() === ""}
            loading={save.isPending}
            onClick={() =>
              save.mutate({
                env_id: env.id,
                id: s.id,
                ...draft,
                properties: draft.properties.filter((p) => p.from && p.to),
              })
            }
          >
            {t("mk.save")}
          </Button>
        </div>
      )}
    </Panel>
  );
}

function Preview({ id }: { id: string }) {
  const { env } = useScope();
  const q = useOpQuery<SyncPreview>("audiences.preview_sync", { env_id: env.id, id });
  const p = q.data;
  const n = (v: number | undefined) => (v == null ? "—" : formatNumber(v));
  return (
    <Panel className="flex flex-col gap-4 p-5">
      <h2 className="font-medium text-body">{t("mk.next_run_preview")}</h2>
      {q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : q.isError ? (
        <ErrorFix error={q.error} className="text-body" />
      ) : (
        <>
          <dl className="grid grid-cols-3 gap-3">
            {(
              [
                ["adds", p?.adds],
                ["updates", p?.updates],
                ["removes", p?.removes],
                ["skipped", p?.skipped],
                ["dsr_pending", p?.dsr_pending],
              ] as const
            ).map(([k, v]) => (
              <div key={k} className="flex flex-col gap-0.5">
                <dt className="text-meta text-muted-foreground">{label("pv", k)}</dt>
                <dd className="font-medium text-body tabular-nums">{n(v)}</dd>
              </div>
            ))}
          </dl>
          {(p?.samples.length ?? 0) > 0 && (
            <ul className="flex flex-col divide-y rounded-lg border">
              {p?.samples.map((x) => (
                <li
                  key={`${x.action}-${x.user_id}`}
                  className="flex min-w-0 flex-col gap-1 px-3 py-2"
                >
                  <span className="flex items-center gap-2 text-body">
                    <span className="w-14 shrink-0 text-muted-foreground">
                      {label("act", x.action)}
                    </span>
                    <span className="truncate font-mono text-meta">{x.match ?? x.user_id}</span>
                  </span>
                  {Object.keys(x.props).length > 0 && (
                    <JsonInspector label={x.match ?? x.user_id} value={x.props} />
                  )}
                </li>
              ))}
            </ul>
          )}
        </>
      )}
    </Panel>
  );
}

function LastRun({ sync: s }: { sync: AudienceSync }) {
  const r = s.last_result;
  if (!r) return null;
  const errors = r.errors ?? [];
  return (
    <Panel className="flex flex-col gap-3 p-5">
      <h2 className="font-medium text-body">{t("mk.last_run")}</h2>
      <p className="text-body tabular-nums">{resultLine(r)}</p>
      {errors.length > 0 && (
        <div className="flex min-w-0 flex-col gap-1">
          <h3 className="font-semibold text-meta">{t("mk.errors")}</h3>
          {/* messages start in one column after the user id (FactsList right-aligns values) */}
          <ul className="grid min-w-0 grid-cols-[max-content_minmax(0,1fr)] gap-x-4">
            {errors.slice(0, 20).map((e, i) => {
              const msg = e.message ?? JSON.stringify(e);
              return (
                // biome-ignore lint/suspicious/noArrayIndexKey: errors are positional
                <li key={i} className="col-span-2 grid min-h-7 grid-cols-subgrid items-center">
                  <span className="truncate text-meta text-muted-foreground">
                    {e.user_id ? <Mono copy={false}>{e.user_id}</Mono> : "—"}
                  </span>
                  <span title={msg} className="truncate text-body text-destructive-foreground">
                    {msg}
                  </span>
                </li>
              );
            })}
          </ul>
        </div>
      )}
    </Panel>
  );
}

interface Member {
  user_id: string;
  remote_id: string | null;
  ket_created: boolean;
  dsr: boolean;
  updated_at: string;
}

function Members({ id }: { id: string }) {
  const { env } = useScope();
  const q = useOpPages<{ members: Member[]; next: string | null }>("audiences.list_sync_members", {
    env_id: env.id,
    id,
    limit: 100,
  });
  const columns: Column<Member>[] = [
    { id: "user", header: t("mk.user"), cell: (m) => <Mono copy={false}>{m.user_id}</Mono> },
    {
      id: "remote",
      header: t("mk.remote_id"),
      cell: (m) => (m.remote_id ? <Mono copy={false}>{m.remote_id}</Mono> : "—"),
    },
    {
      id: "created",
      header: t("mk.created_by_ket"),
      hideable: true,
      cell: (m) => (m.ket_created ? t("mk.yes") : t("mk.no")),
    },
    {
      id: "dsr",
      header: t("mk.dsr"),
      hideable: true,
      cell: (m) => (m.dsr ? t("mk.dsr_pending") : "—"),
    },
    {
      id: "at",
      header: t("mk.updated"),
      className: "whitespace-nowrap",
      cell: (m) => <Ago iso={m.updated_at} />,
    },
  ];
  return (
    <section className="flex flex-col gap-3">
      <h2 className="text-section">{t("mk.members")}</h2>
      <DataGrid
        id="mk-sync-members"
        label={t("mk.members")}
        columns={columns}
        rows={q.data?.pages.flatMap((p) => p.members)}
        rowKey={(m) => m.user_id}
        loading={q.isPending}
        paging={q}
      />
    </section>
  );
}
