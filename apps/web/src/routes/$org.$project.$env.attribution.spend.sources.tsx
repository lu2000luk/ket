// Ad spend sources (22 §9, §10, #423): where spend comes from (platform syncs, uploads, sheets, scripts), each with
// its status, freshness and last run; a sync runs one now. "Add source → From template" (22 §9.7): pick a platform
// of the script source pack, commit its script to the env branch (git_commits.create, the script editor's save path),
// fill the secrets it names and create the source. A newer template shows as "Template updated" with the diff; an
// edited copy is never overwritten. "Add source → Sheet / Object store / Analytics table" and "Edit mapping" open
// the column-map editor with its live preview (22 §9.6, #542).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { ChevronDown, RefreshCw, Wallet } from "lucide-react";
import { type FormEvent, useState } from "react";
import { MappingSheet, type NewKind, NewSourceSheet } from "@/components/ad-spend/source-sheet";
import { UnifiedDiff } from "@/components/agent/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { platformName, spendCrumbs, spendTabs } from "@/components/marketing/ad-spend";
import { label, useScope } from "@/components/marketing/shared";
import { Page, PageHeader } from "@/components/page";
import { Ago, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError, TableSkeleton } from "@/components/states";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import type { ColumnMap } from "@/lib/ad-spend";
import { ApiError, invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { hunks, lineDiff } from "@/lib/diff";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/sources")({
  head: () => ({ meta: [{ title: `${t("mk.spend_sources")} · Ket` }] }),
  component: SourcesPage,
});

type Template = NonNullable<Out<"ad_spend_sources.templates">["templates"]>[number];

const STATUS_TONE = {
  missing: "neutral",
  current: "success",
  update_available: "info",
  edited: "warning",
} as const;

interface Source {
  id: string;
  name: string;
  kind: string;
  platform: string | null;
  status: string;
  status_reason?: string | null;
  enabled: boolean;
  template?: string | null;
  currency?: string | null;
  last_success_at?: string | null;
  freshness_hours?: number | null;
  last_error?: string | null;
  last_run?: { status: string; stats?: Record<string, unknown> } | null;
  column_map?: ColumnMap | null;
}

const MAPPED = new Set(["upload", "sheet", "object_store", "table"]);

function SourcesPage() {
  const { org, project, env } = useScope();
  const allowed = can(project, "ad_spend:read");
  const q = useOpPages<{ sources: Source[]; next?: string | null }>(
    "ad_spend_sources.list",
    { env_id: env.id, limit: 100 },
    { enabled: allowed },
  );
  const templates = useOpQuery<Out<"ad_spend_sources.templates">>(
    "ad_spend_sources.templates",
    { env_id: env.id },
    { enabled: allowed },
  );
  const [open, setOpen] = useState(false);
  const [adding, setAdding] = useState<NewKind | null>(null);
  const [mapping, setMapping] = useState<Source | null>(null);
  const sync = useSave("ad_spend_sources.sync", undefined, t("mk.spend_sync_started"));
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const write = can(project, "ad_spend:write");
  const byTemplate = new Map((templates.data?.templates ?? []).map((tp) => [tp.id, tp]));
  // a table source copies values the SQL editor reads: it needs sql:read and pii:read too
  const tables = can(project, "sql:read") && can(project, "pii:read");
  const add = write && (
    <Menu>
      <MenuTrigger render={<Button />}>
        {t("ads.add")}
        <ChevronDown aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        {can(project, "scripts:write") && (
          <>
            <MenuItem onClick={() => setOpen(true)}>{t("ads.from_template")}</MenuItem>
            <MenuSeparator />
          </>
        )}
        <MenuItem onClick={() => setAdding("sheet")}>{t("ads.kind_sheet")}</MenuItem>
        <MenuItem onClick={() => setAdding("object_store")}>{t("ads.kind_object_store")}</MenuItem>
        {tables && <MenuItem onClick={() => setAdding("table")}>{t("ads.kind_table")}</MenuItem>}
      </MenuPopup>
    </Menu>
  );
  const columns: Column<Source>[] = [
    {
      id: "name",
      header: t("mk.spend_source"),
      title: (s) => s.name,
      cell: (s) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{s.name}</span>
          {s.platform && (
            <span className="truncate text-meta text-muted-foreground">
              {platformName(s.platform)}
            </span>
          )}
        </span>
      ),
    },
    { id: "kind", header: t("mk.spend_kind"), cell: (s) => label("spend_kind", s.kind) },
    {
      id: "status",
      header: t("mk.status"),
      cell: (s) => {
        const tp = s.template ? byTemplate.get(s.template) : undefined;
        return (
          <div className="flex flex-wrap items-center gap-1.5">
            <StatusBadge
              status={s.enabled ? s.status : "disabled"}
              title={s.status_reason ?? s.last_error ?? undefined}
            />
            {tp?.status === "update_available" && (
              <StatusBadge tone="info" label={t("ads.template_updated")} />
            )}
            {tp?.status === "edited" && (
              <StatusBadge tone="neutral" label={t("ads.template_edited")} />
            )}
          </div>
        );
      },
    },
    {
      id: "synced",
      header: t("mk.spend_last_success"),
      cell: (s) => <Ago at={s.last_success_at} />,
    },
    {
      id: "rows",
      header: t("mk.spend_last_rows"),
      numeric: true,
      hideable: true,
      cell: (s) => {
        const n = s.last_run?.stats?.written;
        return typeof n === "number" ? formatNumber(n) : "—";
      },
    },
    {
      id: "currency",
      header: t("mk.spend_currency"),
      hideable: true,
      defaultHidden: true,
      cell: (s) => s.currency ?? "—",
    },
    ...(write
      ? ([
          {
            id: "actions",
            header: <span className="sr-only">{t("mk.actions")}</span>,
            label: t("mk.actions"),
            sticky: true,
            hideable: false,
            cell: (s) => (
              <span className="flex items-center justify-end gap-1">
                {MAPPED.has(s.kind) && (s.kind !== "table" || tables) && (
                  <Button size="xs" variant="ghost" onClick={() => setMapping(s)}>
                    {t("ads.edit_mapping")}
                  </Button>
                )}
                {s.kind !== "upload" && (
                  <Button
                    size="xs"
                    variant="ghost"
                    disabled={sync.isPending || !s.enabled}
                    onClick={() => sync.mutate({ env_id: env.id, id: s.id })}
                  >
                    <RefreshCw aria-hidden />
                    {t("mk.spend_sync")}
                  </Button>
                )}
              </span>
            ),
          },
        ] as Column<Source>[])
      : []),
  ];
  return (
    <Page>
      <PageHeader
        title={t("mk.ad_spend")}
        tabs={spendTabs(base)}
        breadcrumb={spendCrumbs(base)}
        actions={add || undefined}
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-spend-sources"
          lines={2}
          label={t("mk.spend_sources")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.sources ?? [])}
          paging={q}
          rowKey={(s) => s.id}
          loading={q.isPending}
          empty={
            <EmptyState
              icon={<Wallet aria-hidden />}
              title={t("mk.spend_no_sources")}
              action={add || undefined}
            />
          }
        />
      )}
      {open && <TemplateDialog onClose={() => setOpen(false)} />}
      {adding && <NewSourceSheet kind={adding} onClose={() => setAdding(null)} />}
      {mapping && <MappingSheet source={mapping} onClose={() => setMapping(null)} />}
    </Page>
  );
}

/** "Add source → From template": pick a platform, write its script, fill its secrets, create the source. */
function TemplateDialog({ onClose }: { onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const q = useOpQuery<Out<"ad_spend_sources.templates">>("ad_spend_sources.templates", {
    env_id: env.id,
    content: true,
  });
  const [picked, setPicked] = useState<string | null>(null);
  const [values, setValues] = useState<Record<string, string>>({});
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const list = q.data?.templates ?? [];
  const tp = list.find((x) => x.id === picked) ?? null;
  const branch = q.data?.ref ?? `env/${env.slug}`;
  // a missing script is written; an older shipped version is replaced; an edited one never
  const writes = tp?.status === "missing" || tp?.status === "update_available";

  async function setSecret(name: string, value: string) {
    try {
      await api.op("secrets.rotate", { project_id: project.id, env_id: env.id, name, value });
    } catch (e) {
      if (!(e instanceof ApiError && e.code === "not_found")) throw e;
      await api.op("secrets.create", { project_id: project.id, name, values: { [env.id]: value } });
    }
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!tp) return;
    setBusy(true);
    setError(null);
    const vars = { title: tp.title ?? "", id: tp.id ?? "", version: tp.version ?? 1 };
    try {
      let pending = false;
      if (writes) {
        const res = await api.op<Out<"git_commits.create">>("git_commits.create", {
          project_id: project.id,
          branch: branch.replace("refs/heads/", ""),
          message: t(
            tp.status === "missing" ? "ads.tpl_commit_message" : "ads.tpl_update_message",
            vars,
          ),
          files: [{ path: tp.path, content: tp.content ?? "" }],
          // 409 when the branch moved since the status was read: never overwrite a newer edit
          ...(q.data?.commit ? { parent: q.data.commit } : {}),
        });
        // the script waits on the forge: its source can be added once the pull request is merged
        pending = toast.pullRequest(res.forge);
      }
      for (const [name, value] of Object.entries(values)) if (value) await setSecret(name, value);
      if (!tp.source_id && !pending)
        await api.op("ad_spend_sources.create", { env_id: env.id, template: tp.id });
      await Promise.all([
        invalidateOp(qc, "ad_spend_sources.list"),
        invalidateOp(qc, "secrets.list"),
        invalidateOp(qc, "git_trees.get"),
      ]);
      if (!pending)
        toast.success(
          t(
            !tp.source_id
              ? "ads.tpl_done"
              : writes
                ? "ads.tpl_updated_done"
                : "ads.tpl_secrets_done",
            vars,
          ),
        );
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-2xl">
        <form onSubmit={submit} autoComplete="off">
          <DialogHeader>
            <DialogTitle>{t("ads.tpl_title")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {q.isError ? (
              <QueryError error={q.error} retry={() => q.refetch()} />
            ) : !q.data ? (
              <TableSkeleton rows={6} cols={2} />
            ) : (
              <fieldset className="grid gap-1.5 sm:grid-cols-2">
                <legend className="sr-only">{t("ads.tpl_pick")}</legend>
                {list.map((x) => (
                  <label
                    key={x.id}
                    className="flex min-w-0 cursor-pointer items-center justify-between gap-2 rounded-md border px-3 py-2 text-sm hover:bg-accent has-checked:border-primary has-checked:bg-accent has-focus-visible:ring-2 has-focus-visible:ring-ring"
                  >
                    <input
                      type="radio"
                      name="ad-spend-template"
                      className="sr-only"
                      checked={x.id === picked}
                      onChange={() => {
                        setPicked(x.id ?? null);
                        setValues({});
                        setError(null);
                      }}
                    />
                    <span className="min-w-0 truncate font-medium">{x.title}</span>
                    <PickBadge tp={x} />
                  </label>
                ))}
              </fieldset>
            )}
            {tp && (
              <TemplateDetails tp={tp} branch={branch} values={values} setValues={setValues} />
            )}
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button
              type="submit"
              loading={busy}
              disabled={!tp || (!!tp.source_id && !writes && !Object.values(values).some(Boolean))}
            >
              {!tp?.source_id
                ? t("ads.tpl_submit")
                : writes
                  ? t("ads.tpl_submit_update")
                  : t("ads.tpl_submit_secrets")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

/** One badge per platform: a newer or edited script first, then whether its source exists or it is in the repo. */
function PickBadge({ tp }: { tp: Template }) {
  if (tp.status === "update_available" || tp.status === "edited")
    return (
      <StatusBadge
        tone={STATUS_TONE[tp.status]}
        label={t(`ads.tpl_status_${tp.status}` as MessageKey)}
      />
    );
  if (tp.source_id) return <StatusBadge tone="success" label={t("ads.tpl_added")} />;
  if (tp.status === "current")
    return <StatusBadge tone="success" label={t("ads.tpl_status_current")} />;
  return null;
}

function TemplateDetails({
  tp,
  branch,
  values,
  setValues,
}: {
  tp: Template;
  branch: string;
  values: Record<string, string>;
  setValues: (v: Record<string, string>) => void;
}) {
  const { env } = Route.useRouteContext();
  const diff =
    tp.repo_content != null && tp.content != null
      ? hunks(lineDiff(tp.repo_content, tp.content))
      : null;

  return (
    <div className="flex flex-col gap-3">
      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
        <dt className="text-muted-foreground">{t("ads.tpl_path")}</dt>
        <dd className="min-w-0 truncate">
          <code className="text-xs">{tp.path}</code>
        </dd>
        <dt className="text-muted-foreground">{t("ads.tpl_api")}</dt>
        <dd>{tp.api}</dd>
        <dt className="text-muted-foreground">{t("ads.tpl_hosts")}</dt>
        <dd className="min-w-0 break-all">
          <code className="text-xs">{(tp.hosts ?? []).join(", ")}</code>
        </dd>
      </dl>
      {tp.status === "missing" && (
        <p className="text-muted-foreground text-sm">
          {t("ads.tpl_writes", { path: tp.path ?? "", env: branch.replace(/^env\//, "") })}
        </p>
      )}
      {tp.status === "update_available" && (
        <p className="text-sm">{t("ads.tpl_update", { version: tp.version ?? 1 })}</p>
      )}
      {tp.status === "edited" && <p className="text-sm">{t("ads.tpl_edited_kept")}</p>}
      {diff && (
        <div className="flex flex-col gap-1">
          <span className="text-muted-foreground text-xs">{t("ads.tpl_diff")}</span>
          <UnifiedDiff diff={diff} className="max-h-64" />
        </div>
      )}
      <fieldset className="flex flex-col gap-2">
        <legend className="mb-1 font-medium text-sm">
          {t("ads.tpl_secrets", { env: env.name })}
        </legend>
        {(tp.secrets ?? []).map((s) => (
          <Field key={s.name}>
            <FieldLabel className="flex items-center gap-2">
              <code className="text-xs">{s.name}</code>
              {s.set && <StatusBadge tone="success" label={t("ads.tpl_secret_set")} />}
            </FieldLabel>
            <Input
              type="password"
              autoComplete="new-password"
              aria-label={s.name}
              placeholder={s.set ? "••••••" : t("ads.tpl_secret_placeholder", { env: env.name })}
              value={values[s.name ?? ""] ?? ""}
              onChange={(e) => setValues({ ...values, [s.name ?? ""]: e.target.value })}
              required={!s.set}
            />
          </Field>
        ))}
      </fieldset>
    </div>
  );
}
