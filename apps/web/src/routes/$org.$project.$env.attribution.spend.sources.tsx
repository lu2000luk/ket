// /attribution/spend/sources (22 §9, §9.7): the environment's ad spend sources and "Add source → From template":
// pick a platform of the script source pack, commit its script to the env branch (git_commits.create, the script
// editor's save path), fill the secrets it names and create the source. A newer template shows as "Template updated"
// with the diff; an edited copy is never overwritten.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { ChevronDown } from "lucide-react";
import { type FormEvent, useState } from "react";
import { UnifiedDiff } from "@/components/agent/parts";
import { Page, PageHeader } from "@/components/page";
import { Ago } from "@/components/settings/kit";
import { EmptyState, QueryError, TableSkeleton } from "@/components/states";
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
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { ApiError, invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { hunks, lineDiff } from "@/lib/diff";
import { type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/sources")({
  component: SpendSources,
});

type Template = NonNullable<Out<"ad_spend_sources.templates">["templates"]>[number];

const STATUS_TONE = {
  missing: "neutral",
  current: "success",
  update_available: "info",
  edited: "warning",
} as const;

function SpendSources() {
  const { project, env } = Route.useRouteContext();
  const sources = useOpQuery<Out<"ad_spend_sources.list">>("ad_spend_sources.list", {
    env_id: env.id,
    limit: 200,
  });
  const templates = useOpQuery<Out<"ad_spend_sources.templates">>("ad_spend_sources.templates", {
    env_id: env.id,
  });
  const [open, setOpen] = useState(false);
  const write = can(project, "ad_spend:write") && can(project, "scripts:write");
  const byTemplate = new Map((templates.data?.templates ?? []).map((tp) => [tp.id, tp]));
  const list = sources.data?.sources ?? [];

  const add = write && (
    <Menu>
      <MenuTrigger render={<Button />}>
        {t("ads.add")}
        <ChevronDown aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => setOpen(true)}>{t("ads.from_template")}</MenuItem>
      </MenuPopup>
    </Menu>
  );

  return (
    <Page>
      <PageHeader
        title={t("ads.title")}
        description={list.length ? t("ads.count", { n: list.length }) : undefined}
        actions={sources.data && list.length === 0 ? undefined : add}
      />
      {sources.isError ? (
        <QueryError error={sources.error} retry={() => sources.refetch()} />
      ) : !sources.data ? (
        <TableSkeleton rows={4} cols={4} />
      ) : list.length === 0 ? (
        <EmptyState title={t("ads.empty")} action={add || undefined} />
      ) : (
        <Table aria-label={t("ads.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("ads.col_name")}</TableHead>
              <TableHead>{t("ads.col_platform")}</TableHead>
              <TableHead>{t("ads.col_status")}</TableHead>
              <TableHead className="text-end">{t("ads.col_synced")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {list.map((s) => {
              const tp = s.template ? byTemplate.get(s.template) : undefined;
              return (
                <TableRow key={s.id}>
                  <TableCell className="font-medium">{s.name}</TableCell>
                  <TableCell>
                    <code className="text-xs">{s.platform}</code>
                  </TableCell>
                  <TableCell>
                    <div className="flex flex-wrap items-center gap-1.5">
                      <StatusBadge status={s.status} />
                      {tp?.status === "update_available" && (
                        <StatusBadge tone="info" label={t("ads.template_updated")} />
                      )}
                      {tp?.status === "edited" && (
                        <StatusBadge tone="neutral" label={t("ads.template_edited")} />
                      )}
                    </div>
                  </TableCell>
                  <TableCell className="text-end tabular-nums">
                    <Ago at={s.last_sync_at} />
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      )}
      {open && <TemplateDialog onClose={() => setOpen(false)} />}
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
      if (writes)
        await api.op("git_commits.create", {
          project_id: project.id,
          branch: branch.replace(/^refs\/heads\//, ""),
          message: t(
            tp.status === "missing" ? "ads.tpl_commit_message" : "ads.tpl_update_message",
            vars,
          ),
          files: [{ path: tp.path, content: tp.content ?? "" }],
          // 409 when the branch moved since the status was read: never overwrite a newer edit
          ...(q.data?.commit ? { parent: q.data.commit } : {}),
        });
      for (const [name, value] of Object.entries(values)) if (value) await setSecret(name, value);
      if (!tp.source_id)
        await api.op("ad_spend_sources.create", { env_id: env.id, template: tp.id });
      await Promise.all([
        invalidateOp(qc, "ad_spend_sources.list"),
        invalidateOp(qc, "secrets.list"),
        invalidateOp(qc, "git_trees.get"),
      ]);
      toast.success(
        t(
          !tp.source_id ? "ads.tpl_done" : writes ? "ads.tpl_updated_done" : "ads.tpl_secrets_done",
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
