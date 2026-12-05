// Backup screens (13 §11): `/admin/backups` (instance), `/:org/settings/backups` (org) and the project's
// `/settings/backups` (project and env plans, env column). Tabs Plans | Runs | Restores | Maintenance; the plan
// editor (backup-plan-editor.tsx), the run drawer (header facts, contents, Download, Verify, Restore) and the restore
// wizard (restore-wizard.tsx).

import type { Schemas } from "@ket/api";
import {
  ArchiveRestore,
  CalendarClock,
  Download,
  Ellipsis,
  HardDriveDownload,
  History,
  Pencil,
  Play,
  Plus,
  Power,
  RefreshCw,
  ShieldCheck,
  Trash2,
  Upload,
  Wrench,
} from "lucide-react";
import { type ReactNode, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { kindLabel } from "@/components/kind-label";
import { FactsList, HideWhenEmpty, Page, PageHeader, Panel } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge as Status, type Tone } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Disclosure } from "@/components/ui/disclosure";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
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
import { useOpQuery } from "@/lib/api";
import { describeSchedule, durationSec, ratio } from "@/lib/backups";
import { formatBytes } from "@/lib/crashes";
import { useOpAll } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can, type MeEnv, type MeOrg, type MeProject } from "@/lib/session";
import { toast } from "@/lib/toast";
import { PlanEditor } from "./backup-plan-editor";
import { Ago, ConfirmDialog, useSave, when } from "./kit";
import { ReportView, RestoreWizard } from "./restore-wizard";

export type Plan = Schemas["BackupPlan"];
export type Backup = Schemas["Backup"];
export type Restore = Schemas["Restore"];
export type Maintenance = Schemas["Maintenance"];

/** Where the backup screens are: the instance (admin), one org, or one project (its envs). */
export interface BackupPlace {
  kind: "instance" | "org" | "project";
  org: MeOrg;
  /** the project page's project */
  project?: MeProject;
  /** every org the member sees (names of envs and projects on the admin page) */
  orgs: MeOrg[];
}

/** Ids → names of the projects and envs the member sees, and the slug a restore asks to type. */
export function lookup(place: BackupPlace) {
  const projects = new Map<string, MeProject>();
  const envs = new Map<string, { env: MeEnv; project: MeProject }>();
  for (const o of place.orgs)
    for (const p of o.projects) {
      projects.set(p.id, p);
      for (const e of p.environments) envs.set(e.id, { env: e, project: p });
    }
  return { projects, envs };
}

/** What a scope is called on screen: "Instance", the org, "app", "app / production". */
export function scopeName(
  place: BackupPlace,
  s: {
    scope?: string;
    kind?: string;
    org_id?: string | null;
    project_id?: string | null;
    env_id?: string | null;
  },
): string {
  const kind = s.scope ?? s.kind;
  const { projects, envs } = lookup(place);
  if (kind === "instance") return t("bk.scope_instance");
  if (kind === "org") return place.orgs.find((o) => o.id === s.org_id)?.name ?? s.org_id ?? "";
  if (kind === "project") return projects.get(s.project_id ?? "")?.name ?? s.project_id ?? "";
  const e = envs.get(s.env_id ?? "");
  return e ? `${e.project.name} / ${e.env.name}` : (s.env_id ?? "");
}

/** The text a restore asks to type for a target scope: "instance" or the scope's slug. */
export function scopeSlug(
  place: BackupPlace,
  s: { kind: string; org_id?: string | null; project_id?: string | null; env_id?: string | null },
): string {
  const { projects, envs } = lookup(place);
  if (s.kind === "instance") return "instance";
  if (s.kind === "org") return place.orgs.find((o) => o.id === s.org_id)?.slug ?? s.org_id ?? "";
  if (s.kind === "project") return projects.get(s.project_id ?? "")?.slug ?? s.project_id ?? "";
  return envs.get(s.env_id ?? "")?.env.slug ?? s.env_id ?? "";
}

/** The rows a place shows (13 §11: the instance, the org's own, or the project's and its envs'). */
function inPlace(place: BackupPlace, row: { scope?: string; project_id?: string | null }) {
  if (place.kind === "instance") return row.scope === "instance";
  if (place.kind === "org") return row.scope === "org";
  return row.project_id === place.project?.id;
}

const STATUS_TONE: Record<string, Tone> = {
  uploading: "info",
  verifying: "info",
  ok_with_warnings: "warning",
  deleted: "neutral",
};

export function BackupStatus({ status, title }: { status?: string | null; title?: string }) {
  if (!status) return <Status status={null} />;
  return (
    <Status
      status={status}
      tone={STATUS_TONE[status]}
      title={title}
      label={t(`bk.status_${status}` as MessageKey) ?? status}
    />
  );
}

/** A destination as its logo and name: an integration install, Download or a server folder. */
export function DestinationLabel({
  destination,
  installs,
}: {
  destination: Record<string, unknown> | undefined;
  installs: Map<string, Install>;
}) {
  const kind = destination?.kind as string | undefined;
  if (kind === "integration") {
    const id = String(destination?.integration_id ?? "");
    const i = installs.get(id) ?? [...installs.values()].find((x) => x.name === id);
    return (
      <span
        className="inline-flex min-w-0 max-w-full items-center gap-1.5 align-middle [&_svg]:size-3.5 [&_svg]:shrink-0"
        title={kindLabel("backup_target", i?.kind ?? "s3")}
      >
        {kindIcon(i?.kind ?? "s3")}
        <span className="truncate">{i?.name ?? id}</span>
      </span>
    );
  }
  const Icon = kind === "local" ? HardDriveDownload : Download;
  return (
    <span className="inline-flex min-w-0 max-w-full items-center gap-1.5 align-middle">
      <Icon aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
      <span className="truncate">
        {kind === "local"
          ? String(destination?.path ?? t("bk.dest_local"))
          : t(kind === "staging" ? "bk.dest_staging" : "bk.dest_download")}
      </span>
    </span>
  );
}

type Install = Schemas["Integration"];

/** The org's (and the project's) `backup_target` installs by id. */
export function useTargets(place: BackupPlace) {
  const q = useOpAll<Schemas["IntegrationsListOutput"]>(
    "integrations.list",
    {
      org_id: place.org.id,
      capability: "backup_target",
      limit: 200,
      ...(place.project ? { project_id: place.project.id } : {}),
    },
    { enabled: can(place.org, "integrations:read") },
  );
  const list = q.data?.integrations ?? [];
  return { list, byId: new Map(list.map((i) => [i.id ?? "", i])) };
}

// --- the page ----------------------------------------------------------------------------------------------------

type Tab = "plans" | "runs" | "restores" | "maintenance";

export function BackupsPage({ place, title }: { place: BackupPlace; title: string }) {
  const org = place.org;
  const write = can(org, "backups:write");
  const admin = can(org, "backups:admin");
  // backups.upload_url needs backups:write and data:export (the run drawer's Download check)
  const uploader = write && can(org, "data:export");
  const [tab, setTab] = useState<Tab>("plans");
  const [editing, setEditing] = useState<Plan | "new" | null>(null);
  const [restoring, setRestoring] = useState<{ backup?: Backup; upload?: boolean } | null>(null);
  const scopeInput = scopeOfPlace(place);
  const adhoc = useSave<Backup>(
    "backups.create",
    () => {
      setTab("runs");
    },
    t("bk.backup_started"),
  );
  const hasMaintenance = place.kind !== "org";
  return (
    <Page className="gap-6">
      <PageHeader
        title={title}
        actions={
          <>
            {admin && (
              <Button variant="outline" onClick={() => setRestoring({})}>
                <ArchiveRestore aria-hidden />
                {t("bk.restore")}
              </Button>
            )}
            {write && (
              <HideWhenEmpty>
                <Button onClick={() => setEditing("new")}>
                  <Plus aria-hidden />
                  {t("bk.new_plan")}
                </Button>
              </HideWhenEmpty>
            )}
          </>
        }
        overflow={
          (write || admin) && (
            <>
              {write && (
                <MenuItem
                  onClick={() => adhoc.mutate({ ...scopeInput, destination: { kind: "download" } })}
                >
                  <HardDriveDownload aria-hidden />
                  {t("bk.backup_to_file")}
                </MenuItem>
              )}
              {admin && uploader && (
                <MenuItem onClick={() => setRestoring({ upload: true })}>
                  <Upload aria-hidden />
                  {t("bk.upload_backup")}
                </MenuItem>
              )}
            </>
          )
        }
      />
      {hasMaintenance && <MaintenanceBanner place={place} />}
      <Tabs value={tab} onValueChange={(v) => setTab(v as Tab)}>
        <TabsList>
          <TabsTab value="plans">{t("bk.tab_plans")}</TabsTab>
          <TabsTab value="runs">{t("bk.tab_runs")}</TabsTab>
          <TabsTab value="restores">{t("bk.tab_restores")}</TabsTab>
          {hasMaintenance && <TabsTab value="maintenance">{t("bk.tab_maintenance")}</TabsTab>}
        </TabsList>
        <TabsPanel value="plans">
          <PlansGrid
            place={place}
            onEdit={(p) => setEditing(p)}
            onNew={write ? () => setEditing("new") : undefined}
          />
        </TabsPanel>
        <TabsPanel value="runs">
          <RunsGrid place={place} onRestore={(b) => setRestoring({ backup: b })} />
        </TabsPanel>
        <TabsPanel value="restores">
          <RestoresGrid place={place} onRestore={admin ? () => setRestoring({}) : undefined} />
        </TabsPanel>
        {hasMaintenance && (
          <TabsPanel value="maintenance">
            <MaintenancePanel place={place} />
          </TabsPanel>
        )}
      </Tabs>
      <Sheet open={!!editing} onOpenChange={(o) => !o && setEditing(null)}>
        {editing && (
          <PlanEditor
            // a fresh draft per plan
            key={editing === "new" ? "new" : editing.id}
            place={place}
            plan={editing === "new" ? null : editing}
            onClose={() => setEditing(null)}
          />
        )}
      </Sheet>
      {restoring && (
        <RestoreWizard
          place={place}
          backup={restoring.backup}
          upload={restoring.upload}
          onClose={() => setRestoring(null)}
        />
      )}
    </Page>
  );
}

/** The scope fields of an ad-hoc backup or a new plan of this place. */
export function scopeOfPlace(place: BackupPlace, envId?: string) {
  const base = { org_id: place.org.id };
  if (place.kind === "instance") return { ...base, scope: "instance" as const };
  if (place.kind === "org") return { ...base, scope: "org" as const };
  return envId
    ? { ...base, scope: "env" as const, project_id: place.project?.id, env_id: envId }
    : { ...base, scope: "project" as const, project_id: place.project?.id };
}

// --- plans -------------------------------------------------------------------------------------------------------

function PlansGrid({
  place,
  onEdit,
  onNew,
}: {
  place: BackupPlace;
  onEdit: (p: Plan) => void;
  onNew?: () => void;
}) {
  const org = place.org.id;
  const q = useOpAll<Schemas["BackupPlansListOutput"]>(
    "backup_plans.list",
    place.kind === "project"
      ? { org_id: org, for_project_id: place.project?.id, limit: 200 }
      : { org_id: org, scope: place.kind, limit: 200 },
  );
  const targets = useTargets(place);
  const write = can(place.org, "backups:write");
  const del = can(place.org, "backups:delete");
  const run = useSave<Backup>("backup_plans.run_now", undefined, t("bk.run_started"));
  const toggle = useSave("backup_plans.update", undefined, null);
  const rescan = useSave<Schemas["BackupPlansRescanOutput"]>(
    "backup_plans.rescan",
    (r) => toast.success(t("bk.rescanned", { files: r.files, added: r.added })),
    null,
  );
  const remove = useSave("backup_plans.delete", undefined, t("bk.plan_deleted"));
  const [deleting, setDeleting] = useState<Plan | null>(null);
  const rows = q.data?.plans;
  const lk = lookup(place);
  const columns: Column<Plan>[] = [
    {
      id: "name",
      header: t("bk.col_name"),
      title: (p) => p.name,
      className: "min-w-48",
      cell: (p) => (
        <TwoLine
          primary={<span className="truncate font-medium">{p.name}</span>}
          secondary={
            p.enabled ? (
              <span className="truncate">
                {p.schedule ? describeSchedule(p.schedule) : t("bk.manual_only")}
              </span>
            ) : (
              <span className="truncate">{t("bk.disabled")}</span>
            )
          }
        />
      ),
    },
    ...(place.kind === "project"
      ? [
          {
            id: "env",
            header: t("bk.col_env"),
            cell: (p: Plan) =>
              p.env_id ? (
                <span className="truncate">{lk.envs.get(p.env_id)?.env.name ?? p.env_id}</span>
              ) : (
                <span className="text-muted-foreground">{t("bk.all_envs")}</span>
              ),
          } satisfies Column<Plan>,
        ]
      : []),
    {
      id: "destination",
      header: t("bk.col_destination"),
      className: "max-w-56",
      cell: (p) => <DestinationLabel destination={p.destination} installs={targets.byId} />,
    },
    {
      id: "last",
      header: t("bk.col_last_run"),
      cell: (p) =>
        p.last_backup ? (
          <span className="flex min-w-0 max-w-full items-center gap-2">
            <span className="shrink-0">
              <BackupStatus status={p.last_backup.status} />
            </span>
            <Ago
              at={p.last_backup.finished_at ?? p.last_backup.started_at}
              className="min-w-0 truncate text-muted-foreground"
            />
          </span>
        ) : (
          <span className="text-muted-foreground">{t("bk.never")}</span>
        ),
    },
    {
      id: "size",
      header: t("bk.col_size"),
      numeric: true,
      cell: (p) =>
        p.last_backup?.processed_bytes != null ? formatBytes(p.last_backup.processed_bytes) : "—",
    },
    {
      id: "next",
      header: t("bk.col_next_run"),
      cell: (p) =>
        p.enabled && p.next_run_at ? (
          <time dateTime={p.next_run_at} title={when(p.next_run_at)} className="tabular-nums">
            {when(p.next_run_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("bk.row_actions")}</span>,
      label: t("bk.row_actions"),
      hideable: false,
      sticky: true,
      cell: (p) =>
        write && (
          <span className="flex justify-end">
            <Menu>
              <MenuTrigger
                render={
                  <Button
                    variant="ghost"
                    size="icon-sm"
                    aria-label={t("bk.plan_actions", { name: p.name })}
                  />
                }
              >
                <Ellipsis aria-hidden />
              </MenuTrigger>
              <MenuPopup align="end">
                <MenuItem onClick={() => run.mutate({ org_id: org, plan_id: p.id })}>
                  <Play aria-hidden />
                  {t("bk.run_now")}
                </MenuItem>
                <MenuItem onClick={() => onEdit(p)}>
                  <Pencil aria-hidden />
                  {t("bk.edit")}
                </MenuItem>
                <MenuItem
                  onClick={() => toggle.mutate({ org_id: org, plan_id: p.id, enabled: !p.enabled })}
                >
                  <Power aria-hidden />
                  {p.enabled ? t("bk.disable") : t("bk.enable")}
                </MenuItem>
                {p.destination?.kind === "integration" && (
                  <MenuItem onClick={() => rescan.mutate({ org_id: org, plan_id: p.id })}>
                    <RefreshCw aria-hidden />
                    {t("bk.rescan")}
                  </MenuItem>
                )}
                {del && (
                  <>
                    <MenuSeparator />
                    <MenuItem variant="destructive" onClick={() => setDeleting(p)}>
                      <Trash2 aria-hidden />
                      {t("bk.delete_plan")}
                    </MenuItem>
                  </>
                )}
              </MenuPopup>
            </Menu>
          </span>
        ),
    },
  ];
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  return (
    <>
      <DataGrid
        id="backup-plans"
        label={t("bk.tab_plans")}
        columns={columns}
        rows={rows}
        lines={2}
        loading={q.isPending}
        rowKey={(p) => p.id}
        onOpen={write ? onEdit : undefined}
        empty={
          <EmptyState
            firstRun
            icon={<CalendarClock aria-hidden />}
            title={t("bk.no_plans")}
            action={
              onNew && (
                <Button onClick={onNew}>
                  <Plus aria-hidden />
                  {t("bk.new_plan")}
                </Button>
              )
            }
          />
        }
      />
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("bk.delete_plan_title", { name: deleting?.name ?? "" })}
        description={t("bk.delete_plan_body")}
        confirmLabel={t("bk.delete_plan")}
        onConfirm={() => deleting && remove.mutate({ org_id: org, plan_id: deleting.id })}
      />
    </>
  );
}

// --- runs --------------------------------------------------------------------------------------------------------

const verifyTone = (s?: string | null): Tone =>
  s === "ok" ? "success" : s === "failed" ? "error" : "neutral";

function RunsGrid({ place, onRestore }: { place: BackupPlace; onRestore: (b: Backup) => void }) {
  const org = place.org.id;
  // shortcut: the project page filters the org's catalog in the browser (backups.list has no project filter);
  // add `for_project_id` to the Op when catalogs grow past a few hundred rows
  const q = useOpAll<Schemas["BackupsListOutput"]>(
    "backups.list",
    place.kind === "project"
      ? { org_id: org, limit: 200 }
      : { org_id: org, scope: place.kind, limit: 200 },
  );
  const plans = useOpAll<Schemas["BackupPlansListOutput"]>("backup_plans.list", {
    org_id: org,
    limit: 200,
  });
  const planName = new Map((plans.data?.plans ?? []).map((p) => [p.id, p.name]));
  const rows = q.data?.backups.filter((b) => inPlace(place, b));
  const [open, setOpen] = useState<string | null>(null);
  const lk = lookup(place);
  const i = rows?.findIndex((b) => b.id === open) ?? -1;
  const columns: Column<Backup>[] = [
    {
      id: "started",
      header: t("bk.col_backup"),
      className: "min-w-44",
      cell: (b) => (
        <TwoLine
          primary={
            <time
              dateTime={b.started_at}
              title={when(b.started_at)}
              className="truncate tabular-nums"
            >
              {when(b.started_at)}
            </time>
          }
          secondary={
            <span className="truncate">
              {b.plan_id
                ? (planName.get(b.plan_id) ?? b.plan_id)
                : t(`bk.source_${b.source ?? "manual"}` as MessageKey)}
            </span>
          }
        />
      ),
    },
    ...(place.kind === "project"
      ? [
          {
            id: "env",
            header: t("bk.col_env"),
            cell: (b: Backup) =>
              b.env_id ? (
                <span className="truncate">{lk.envs.get(b.env_id)?.env.name ?? b.env_id}</span>
              ) : (
                <span className="text-muted-foreground">{t("bk.all_envs")}</span>
              ),
          } satisfies Column<Backup>,
        ]
      : []),
    {
      id: "status",
      header: t("bk.col_status"),
      cell: (b) => <BackupStatus status={b.status} title={b.error ?? undefined} />,
    },
    {
      id: "trigger",
      header: t("bk.col_trigger"),
      cell: (b) => t(`bk.source_${b.source ?? "manual"}` as MessageKey),
    },
    {
      id: "size",
      header: t("bk.col_size"),
      numeric: true,
      cell: (b) => <SizeCell raw={b.raw_bytes} stored={b.processed_bytes} />,
    },
    {
      id: "duration",
      header: t("bk.col_duration"),
      numeric: true,
      cell: (b) => formatDuration(durationSec(b.started_at, b.finished_at)),
    },
    {
      id: "consistency",
      header: t("bk.col_consistency"),
      cell: (b) => (b.consistency ? t(`bk.consistency_${b.consistency}` as MessageKey) : <Muted />),
    },
    {
      id: "verify",
      header: t("bk.col_verified"),
      cell: (b) =>
        b.verify_status ? (
          <Status
            status={b.verify_status}
            tone={verifyTone(b.verify_status)}
            label={t(`bk.verify_${b.verify_status}` as MessageKey)}
            title={b.verify_level ? t(`bk.level_${b.verify_level}` as MessageKey) : undefined}
          />
        ) : (
          <Muted />
        ),
    },
  ];
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const current = i >= 0 && rows ? rows[i] : null;
  return (
    <>
      <DataGrid
        id="backup-runs"
        label={t("bk.tab_runs")}
        columns={columns}
        rows={rows}
        lines={2}
        loading={q.isPending}
        rowKey={(b) => b.id}
        onOpen={(b) => setOpen(b.id)}
        empty={<EmptyState icon={<History aria-hidden />} title={t("bk.no_runs")} />}
      />
      <Sheet open={!!current} onOpenChange={(o) => !o && setOpen(null)}>
        {current && rows && (
          <RunDrawer
            place={place}
            backup={current}
            planName={current.plan_id ? planName.get(current.plan_id) : undefined}
            onPrev={i > 0 ? () => setOpen(rows[i - 1].id) : undefined}
            onNext={i < rows.length - 1 ? () => setOpen(rows[i + 1].id) : undefined}
            onRestore={() => {
              setOpen(null);
              onRestore(current);
            }}
          />
        )}
      </Sheet>
    </>
  );
}

function Muted() {
  return <span className="text-muted-foreground">—</span>;
}

/** "18.2 GiB → 4.1 GiB" with the ratio on hover; the stored size alone when the raw one is unknown. */
function SizeCell({ raw, stored }: { raw?: number | null; stored?: number | null }) {
  if (stored == null) return <Muted />;
  const r = ratio(raw, stored);
  return (
    <span title={r ? t("bk.ratio", { ratio: r }) : undefined} className="whitespace-nowrap">
      {raw != null && raw !== stored && (
        <span className="text-muted-foreground">{formatBytes(raw)} → </span>
      )}
      {formatBytes(stored)}
    </span>
  );
}

export function formatDuration(s: number | null): string {
  if (s == null) return "—";
  if (s < 60) return `${s} s`;
  const m = Math.floor(s / 60);
  if (m < 60) return s % 60 ? `${m} min ${s % 60} s` : `${m} min`;
  return `${Math.floor(m / 60)} h ${m % 60} min`;
}

interface Header {
  formatVersion?: number;
  ketVersion?: string;
  processedHash?: string;
  rawHash?: string;
  manifestHash?: string;
  auth?: string;
  encrypted?: boolean;
  compression?: { compressed?: boolean; compAlgo?: string; compLevel?: number };
  encryption?: { cipher?: string; recipients?: { type?: string; kid?: string }[] };
  schema?: { appDbKind?: string; appDb?: string; analyticsKind?: string; analytics?: number };
  contents?: {
    appDb?: { tables?: number; rows?: number };
    analytics?: { mode?: string; tables?: number; rows?: number };
    git?: { repos?: number; objects?: number };
    objects?: { count?: number; bytes?: number; missing?: number };
    keyring?: boolean;
    requestTraces?: boolean;
  };
}

/** The passphrase recipients of a header: whether a restore needs one typed. */
export function needsPassphrase(header: unknown): "required" | "optional" | "no" {
  const h = (header ?? {}) as Header;
  if (!h.encrypted) return "no";
  const types = (h.encryption?.recipients ?? []).map((r) => r.type);
  if (!types.includes("passphrase")) return "no";
  return types.some((x) => x === "keyring" || x === "kms") ? "optional" : "required";
}

function RunDrawer({
  place,
  backup: b,
  planName,
  onPrev,
  onNext,
  onRestore,
}: {
  place: BackupPlace;
  backup: Backup;
  planName?: string;
  onPrev?: () => void;
  onNext?: () => void;
  onRestore: () => void;
}) {
  const org = place.org.id;
  const write = can(place.org, "backups:write");
  const exportable = write && can(place.org, "data:export");
  const admin = can(place.org, "backups:admin");
  const del = can(place.org, "backups:delete");
  const targets = useTargets(place);
  const input = { org_id: org, backup_id: b.id };
  const download = useSave<Schemas["BackupsDownloadOutput"]>(
    "backups.download",
    (d) => {
      window.location.assign(d.url);
    },
    null,
  );
  const verify = useSave("backups.verify", undefined, t("bk.verify_started"));
  const remove = useSave("backups.delete", undefined, t("bk.backup_deleted"));
  const [deleting, setDeleting] = useState(false);
  const h = (b.header ?? {}) as Header;
  const done = b.status === "ok" || b.status === "ok_with_warnings";
  const recipients = (h.encryption?.recipients ?? []).map((r) =>
    r.type === "keyring" && r.kid ? `keyring (${r.kid})` : (r.type ?? ""),
  );
  return (
    <SheetPopup size="md">
      <SheetHeader onPrev={onPrev} onNext={onNext}>
        <SheetTitle className="flex min-w-0 items-center gap-2">
          <span className="truncate">{when(b.started_at)}</span>
          <BackupStatus status={b.status} />
        </SheetTitle>
        <CopyValue value={b.id} textClassName="font-mono text-mono text-muted-foreground" />
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        <div className="flex flex-wrap gap-2">
          {exportable && done && (
            <Button
              size="sm"
              variant="outline"
              loading={download.isPending}
              onClick={() => download.mutate(input)}
            >
              <Download aria-hidden />
              {t("bk.download")}
            </Button>
          )}
          {admin && done && (
            <Button size="sm" variant="outline" onClick={onRestore}>
              <ArchiveRestore aria-hidden />
              {t("bk.restore")}
            </Button>
          )}
          {write && done && (
            <Menu>
              <MenuTrigger
                render={<Button size="sm" variant="outline" loading={verify.isPending} />}
              >
                <ShieldCheck aria-hidden />
                {t("bk.verify")}
              </MenuTrigger>
              <MenuPopup align="start">
                {(["header", "full", "deep"] as const).map((level) => (
                  <MenuItem key={level} onClick={() => verify.mutate({ ...input, level })}>
                    {t(`bk.level_${level}` as MessageKey)}
                  </MenuItem>
                ))}
              </MenuPopup>
            </Menu>
          )}
          {del && (
            <Button
              size="sm"
              variant="ghost"
              className="ms-auto"
              aria-label={t("bk.delete_backup")}
              onClick={() => setDeleting(true)}
            >
              <Trash2 aria-hidden />
            </Button>
          )}
        </div>
        {b.error && (
          <Alert variant="error">
            <AlertTitle>{t("bk.failed")}</AlertTitle>
            <AlertDescription className="[overflow-wrap:anywhere]">{b.error}</AlertDescription>
          </Alert>
        )}
        <FactsList
          facts={[
            { label: t("bk.f_scope"), value: scopeName(place, b) },
            { label: t("bk.f_plan"), value: planName ?? (b.plan_id ? b.plan_id : t("bk.no_plan")) },
            {
              label: t("bk.col_trigger"),
              value: t(`bk.source_${b.source ?? "manual"}` as MessageKey),
            },
            {
              label: t("bk.col_destination"),
              value: <DestinationLabel destination={b.destination} installs={targets.byId} />,
            },
            ...(b.location ? [{ label: t("bk.f_location"), value: b.location, mono: true }] : []),
            { label: t("bk.f_started"), value: when(b.started_at) },
            {
              label: t("bk.col_duration"),
              value: formatDuration(durationSec(b.started_at, b.finished_at)),
            },
            { label: t("bk.f_cut_at"), value: when(b.cut_at) },
            {
              label: t("bk.col_consistency"),
              value: b.consistency ? t(`bk.consistency_${b.consistency}` as MessageKey) : "—",
            },
            {
              label: t("bk.col_size"),
              value: <SizeCell raw={b.raw_bytes} stored={b.processed_bytes} />,
            },
            {
              label: t("bk.col_verified"),
              value: b.verify_status ? (
                <span className="inline-flex items-center gap-2">
                  <Status
                    status={b.verify_status}
                    tone={verifyTone(b.verify_status)}
                    label={t(`bk.verify_${b.verify_status}` as MessageKey)}
                  />
                  {b.verified_at && <Ago at={b.verified_at} className="text-muted-foreground" />}
                </span>
              ) : (
                "—"
              ),
            },
          ]}
        />
        {b.header && (
          <>
            <section className="flex flex-col gap-2">
              <h3 className="text-section">{t("bk.contents")}</h3>
              <ContentsTable h={h} />
            </section>
            <FactsList
              title={t("bk.header")}
              facts={[
                { label: t("bk.f_format"), value: `v${h.formatVersion ?? 1}` },
                ...(h.ketVersion ? [{ label: t("bk.f_ket_version"), value: h.ketVersion }] : []),
                {
                  label: t("bk.f_compression"),
                  value: h.compression?.compressed
                    ? `${h.compression.compAlgo} ${h.compression.compLevel}`
                    : t("bk.none"),
                },
                {
                  label: t("bk.f_encryption"),
                  value: h.encrypted
                    ? recipients.join(" + ") || h.encryption?.cipher
                    : t("bk.none"),
                },
                { label: t("bk.f_auth"), value: h.auth ?? "—" },
                {
                  label: t("bk.f_schema"),
                  value:
                    [h.schema?.appDbKind, h.schema?.analyticsKind].filter(Boolean).join(" · ") ||
                    "—",
                },
                ...(h.processedHash
                  ? [{ label: t("bk.f_processed_hash"), value: h.processedHash, mono: true }]
                  : []),
                ...(h.rawHash ? [{ label: t("bk.f_raw_hash"), value: h.rawHash, mono: true }] : []),
                ...(h.manifestHash
                  ? [{ label: t("bk.f_manifest_hash"), value: h.manifestHash, mono: true }]
                  : []),
              ]}
            />
            <Disclosure title={t("bk.raw_header")}>
              <JsonInspector value={b.header} label={t("bk.raw_header")} />
            </Disclosure>
          </>
        )}
      </SheetBody>
      <ConfirmDialog
        open={deleting}
        onOpenChange={setDeleting}
        title={t("bk.delete_backup")}
        description={t("bk.delete_backup_body")}
        confirmLabel={t("bk.delete_backup")}
        onConfirm={() => remove.mutate(input)}
      />
    </SheetPopup>
  );
}

/** The header's contents as a table: what the file holds, per part (no key needed). */
function ContentsTable({ h }: { h: Header }) {
  const c = h.contents ?? {};
  const n = (v?: number) => (v == null ? "—" : formatNumber(v));
  const rows: [string, ReactNode, ReactNode, ReactNode][] = [
    [t("bk.part_app_db"), n(c.appDb?.tables), n(c.appDb?.rows), "—"],
    [
      c.analytics?.mode
        ? `${t("bk.part_analytics")} (${c.analytics.mode})`
        : t("bk.part_analytics"),
      n(c.analytics?.tables),
      n(c.analytics?.rows),
      "—",
    ],
    [t("bk.part_git"), n(c.git?.repos), n(c.git?.objects), "—"],
    [
      c.objects?.missing
        ? t("bk.part_objects_missing", { n: c.objects.missing })
        : t("bk.part_objects"),
      "—",
      n(c.objects?.count),
      c.objects?.bytes != null ? formatBytes(c.objects.bytes) : "—",
    ],
  ];
  return (
    <Panel className="overflow-hidden">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead>{t("bk.part")}</TableHead>
            <TableHead className="text-end">{t("bk.tables")}</TableHead>
            <TableHead className="text-end">{t("bk.rows")}</TableHead>
            <TableHead className="text-end">{t("bk.bytes")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map(([part, tables, count, bytes]) => (
            <TableRow key={part}>
              <TableCell>{part}</TableCell>
              <TableCell className="text-end tabular-nums">{tables}</TableCell>
              <TableCell className="text-end tabular-nums">{count}</TableCell>
              <TableCell className="text-end tabular-nums">{bytes}</TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </Panel>
  );
}

// --- restores ----------------------------------------------------------------------------------------------------

function RestoresGrid({ place, onRestore }: { place: BackupPlace; onRestore?: () => void }) {
  const q = useOpAll<Schemas["RestoresListOutput"]>("restores.list", {
    org_id: place.org.id,
    limit: 200,
  });
  // the instance page lists every restore; the org and project pages their own scope's
  const rows = q.data?.restores.filter((r) => {
    const s = (r.target_scope ?? {}) as { kind?: string; project_id?: string };
    return place.kind === "instance" || inPlace(place, { scope: s.kind, project_id: s.project_id });
  });
  const [open, setOpen] = useState<string | null>(null);
  const current = rows?.find((r) => r.id === open) ?? null;
  const columns: Column<Restore>[] = [
    {
      id: "started",
      header: t("bk.col_started"),
      className: "min-w-44",
      cell: (r) => (
        <TwoLine
          primary={
            <time
              dateTime={r.started_at}
              title={when(r.started_at)}
              className="truncate tabular-nums"
            >
              {when(r.started_at)}
            </time>
          }
          secondary={
            <span className="truncate font-mono text-mono">{r.backup_id ?? sourceText(r)}</span>
          }
        />
      ),
    },
    { id: "mode", header: t("bk.col_mode"), cell: (r) => t(`bk.mode_${r.mode}` as MessageKey) },
    {
      id: "target",
      header: t("bk.col_target"),
      title: (r) => scopeName(place, (r.target_scope ?? {}) as { kind?: string }),
      cell: (r) => (
        <span className="truncate">
          {scopeName(place, (r.target_scope ?? {}) as { kind?: string })}
        </span>
      ),
    },
    {
      id: "status",
      header: t("bk.col_status"),
      cell: (r) => <BackupStatus status={r.status} title={r.error ?? undefined} />,
    },
    {
      id: "duration",
      header: t("bk.col_duration"),
      numeric: true,
      cell: (r) => formatDuration(durationSec(r.started_at, r.finished_at)),
    },
  ];
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  return (
    <>
      <DataGrid
        id="backup-restores"
        label={t("bk.tab_restores")}
        columns={columns}
        rows={rows}
        lines={2}
        loading={q.isPending}
        rowKey={(r) => r.id}
        onOpen={(r) => setOpen(r.id)}
        empty={
          <EmptyState
            icon={<ArchiveRestore aria-hidden />}
            title={t("bk.no_restores")}
            action={
              onRestore && (
                <Button variant="outline" onClick={onRestore}>
                  {t("bk.restore")}
                </Button>
              )
            }
          />
        }
      />
      <Sheet open={!!current} onOpenChange={(o) => !o && setOpen(null)}>
        {current && (
          <SheetPopup size="lg">
            <SheetHeader>
              <SheetTitle className="flex min-w-0 items-center gap-2">
                <span className="truncate">{t(`bk.mode_${current.mode}` as MessageKey)}</span>
                <BackupStatus status={current.status} />
              </SheetTitle>
              <CopyValue
                value={current.id}
                textClassName="font-mono text-mono text-muted-foreground"
              />
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              {current.error && (
                <Alert variant="error">
                  <AlertTitle>{t("bk.failed")}</AlertTitle>
                  <AlertDescription className="[overflow-wrap:anywhere]">
                    {current.error}
                  </AlertDescription>
                </Alert>
              )}
              <FactsList
                facts={[
                  {
                    label: t("bk.col_target"),
                    value: scopeName(place, (current.target_scope ?? {}) as { kind?: string }),
                  },
                  {
                    label: t("bk.f_source"),
                    value: current.backup_id ?? sourceText(current),
                    mono: true,
                  },
                  { label: t("bk.f_started"), value: when(current.started_at) },
                  {
                    label: t("bk.col_duration"),
                    value: formatDuration(durationSec(current.started_at, current.finished_at)),
                  },
                ]}
              />
              {current.report && <ReportView report={current.report} />}
            </SheetBody>
          </SheetPopup>
        )}
      </Sheet>
    </>
  );
}

const sourceText = (r: Restore) => {
  const s = (r.source ?? {}) as { url?: string; file?: string };
  return s.url ?? s.file ?? "—";
};

// --- maintenance -------------------------------------------------------------------------------------------------

/** The instance's and this place's envs' maintenance state (13 §8.6), with who started it and why. */
function MaintenanceBanner({ place }: { place: BackupPlace }) {
  const q = useOpQuery<Maintenance>(
    "maintenance.get",
    { org_id: place.org.id },
    { refetchInterval: 15_000 },
  );
  const set = useSave("maintenance.set", undefined, t("bk.maintenance_ended"));
  const m = q.data;
  if (!m) return null;
  const lk = lookup(place);
  const envIds = Object.keys(m.envs ?? {}).filter((id) =>
    place.kind === "project" ? lk.envs.get(id)?.project.id === place.project?.id : true,
  );
  const items: {
    key: string;
    label: string;
    info: NonNullable<Maintenance["instance"]>;
    env?: string;
  }[] = [];
  if (m.instance) items.push({ key: "instance", label: t("bk.scope_instance"), info: m.instance });
  for (const id of envIds) {
    const info = m.envs[id];
    if (info)
      items.push({ key: id, label: scopeName(place, { kind: "env", env_id: id }), info, env: id });
  }
  if (items.length === 0) return null;
  const admin = can(place.org, "backups:admin");
  return (
    <div className="flex flex-col gap-2">
      {items.map((x) => (
        <Alert key={x.key} variant="warning">
          <Wrench aria-hidden />
          <AlertTitle>{t("bk.maintenance_on", { scope: x.label })}</AlertTitle>
          <AlertDescription>
            {[byText(x.info.by), x.info.since ? when(x.info.since) : null, x.info.reason]
              .filter(Boolean)
              .join(" · ")}
          </AlertDescription>
          {admin && (
            <div data-slot="alert-action" className="row-span-2 self-center">
              <Button
                size="sm"
                variant="outline"
                loading={set.isPending}
                onClick={() =>
                  set.mutate(
                    x.env
                      ? { org_id: place.org.id, scope: "env", env_id: x.env, on: false }
                      : { org_id: place.org.id, scope: "instance", on: false },
                  )
                }
              >
                {t("bk.end_maintenance")}
              </Button>
            </div>
          )}
        </Alert>
      ))}
    </div>
  );
}

const byText = (by?: string) => {
  if (!by) return null;
  if (by.startsWith("restore:")) return t("bk.by_restore", { id: by.slice(8) });
  if (by.startsWith("member:")) return t("bk.by_member");
  return by;
};

function MaintenancePanel({ place }: { place: BackupPlace }) {
  const q = useOpQuery<Maintenance>("maintenance.get", { org_id: place.org.id });
  const admin = can(place.org, "backups:admin");
  const set = useSave("maintenance.set", undefined, null);
  const [pending, setPending] = useState<{ env?: MeEnv; on: boolean } | null>(null);
  const [reason, setReason] = useState("");
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const m = q.data;
  const rows: {
    key: string;
    label: ReactNode;
    env?: MeEnv;
    on: boolean;
    info?: NonNullable<Maintenance["instance"]>;
  }[] =
    place.kind === "instance"
      ? [
          {
            key: "instance",
            label: t("bk.scope_instance"),
            on: !!m?.instance,
            info: m?.instance ?? undefined,
          },
        ]
      : (place.project?.environments ?? []).map((e) => ({
          key: e.id,
          label: e.name,
          env: e,
          on: !!m?.envs?.[e.id],
          info: m?.envs?.[e.id] ?? undefined,
        }));
  const target = pending?.env ? pending.env.name : t("bk.scope_instance");
  return (
    <Panel className="divide-y">
      {rows.map((r) => (
        <div key={r.key} className="flex min-h-14 items-center gap-4 px-4 py-2">
          <div className="flex min-w-0 flex-1 flex-col">
            <span className="truncate font-medium text-body">{r.label}</span>
            <span className="truncate text-meta text-muted-foreground">
              {r.on && r.info
                ? [byText(r.info.by), r.info.since ? when(r.info.since) : null, r.info.reason]
                    .filter(Boolean)
                    .join(" · ")
                : t("bk.serving")}
            </span>
          </div>
          {r.on && <Status status="paused" tone="warning" label={t("bk.in_maintenance")} />}
          <Switch
            aria-label={t("bk.maintenance_for", {
              scope: typeof r.label === "string" ? r.label : "",
            })}
            checked={r.on}
            disabled={!admin || !m || set.isPending}
            onCheckedChange={(on) => {
              setReason("");
              setPending({ env: r.env, on });
            }}
          />
        </div>
      ))}
      <MaintenanceConfirm
        open={!!pending}
        onOpenChange={(o) => !o && setPending(null)}
        on={!!pending?.on}
        target={target}
        reason={reason}
        setReason={setReason}
        onConfirm={() => {
          if (!pending) return;
          set.mutate({
            org_id: place.org.id,
            on: pending.on,
            ...(pending.env ? { scope: "env", env_id: pending.env.id } : { scope: "instance" }),
            ...(pending.on && reason.trim() ? { reason: reason.trim() } : {}),
          });
          setPending(null);
        }}
      />
    </Panel>
  );
}

function MaintenanceConfirm({
  open,
  onOpenChange,
  on,
  target,
  reason,
  setReason,
  onConfirm,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  on: boolean;
  target: string;
  reason: string;
  setReason: (s: string) => void;
  onConfirm: () => void;
}) {
  return (
    <ConfirmDialog
      open={open}
      onOpenChange={onOpenChange}
      destructive={on}
      title={
        on
          ? t("bk.maintenance_start_title", { scope: target })
          : t("bk.maintenance_end_title", { scope: target })
      }
      description={on ? t("bk.maintenance_start_body") : t("bk.maintenance_end_body")}
      confirmLabel={on ? t("bk.start_maintenance") : t("bk.end_maintenance")}
      onConfirm={onConfirm}
      extra={
        on && (
          <Input
            aria-label={t("bk.reason")}
            placeholder={t("bk.reason_placeholder")}
            value={reason}
            onChange={(e) => setReason(e.target.value)}
          />
        )
      }
    />
  );
}
