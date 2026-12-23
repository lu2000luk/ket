// Cloudflare → Logpush (28 §9, #588): the environment's jobs with their delivery state, the ones at Cloudflare that
// already push to Ket, and a job's filter, sampling, edge mode, annotations and key.
import { Pause, Play, Trash2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import {
  Ago,
  ConfirmButton,
  Facts,
  type FieldSpec,
  Section,
  SettingsForm,
  useSave,
} from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { fmtBytes } from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { datasetLabel, type Job } from "@/lib/cloudflare";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import JobDialog, { PastedJob } from "./logpush-step";
import type { CfContext } from "./page";
import { DeliveryBadge } from "./parts";

type JobsPage = Out<"cloudflare_logpush.list">;
type Issued = Out<"cloudflare_logpush.create">;

export function CloudflareLogpush({
  c,
  creating,
  onCreating,
}: {
  c: CfContext;
  creating: boolean;
  onCreating: (o: boolean) => void;
}) {
  const env = { env_id: c.env.id };
  const [open, setOpen] = useState<string | null>(null);
  const [deleting, setDeleting] = useState<Job | null>(null);
  const list = useOpPages<JobsPage>("cloudflare_logpush.list", { ...env, limit: 100 });
  const rows = list.data?.pages.flatMap((p) => p.jobs ?? []);
  const update = useSave("cloudflare_logpush.update");
  const remove = useOpMutation("cloudflare_logpush.delete", {
    onSuccess: () => {
      toast.success(t("cf.job_deleted"));
      setOpen(null);
    },
    onError: (e) => toast.error(e),
  });
  const columns: Column<Job>[] = [
    {
      id: "dataset",
      header: t("cf.dataset"),
      className: "min-w-48",
      title: (j) => j.name,
      cell: (j) => (
        <TwoLine
          primary={datasetLabel(j.dataset ?? "")}
          secondary={
            j.scope_name ||
            j.scope_id ||
            t(j.scope === "zone" ? "cf.scope_zone" : "cf.scope_account")
          }
        />
      ),
    },
    {
      id: "delivery",
      header: t("cf.delivery"),
      title: (j) => j.delivery?.reason ?? undefined,
      cell: (j) =>
        j.enabled === false ? (
          <span className="text-muted-foreground">{t("cf.paused")}</span>
        ) : (
          <DeliveryBadge delivery={j.delivery} />
        ),
    },
    { id: "last", header: t("cf.last_delivery"), cell: (j) => <Ago at={j.last_delivery_at} /> },
    {
      id: "items",
      header: t("cf.records"),
      numeric: true,
      cell: (j) => formatNumber(j.counters?.items ?? 0),
    },
    {
      id: "bytes",
      header: t("cf.data"),
      numeric: true,
      className: "max-lg:hidden",
      cell: (j) => fmtBytes(j.counters?.bytes ?? 0),
    },
  ];
  return (
    <>
      <Section variant="bare">
        {list.isError && !list.data ? (
          <QueryError error={list.error} retry={() => list.refetch()} className="" />
        ) : (
          <DataGrid
            id="cloudflare-logpush"
            label={t("cf.jobs")}
            lines={2}
            columns={columns}
            rows={rows}
            loading={list.isPending}
            paging={list}
            rowKey={(j) => j.id ?? ""}
            onOpen={(j) => setOpen(j.id ?? null)}
            rowActions={(j) => [
              c.write &&
                c.manages(j.integration_id) && {
                  id: "pause",
                  label: t(j.enabled === false ? "cf.resume" : "cf.pause"),
                  icon: j.enabled === false ? <Play aria-hidden /> : <Pause aria-hidden />,
                  onSelect: () =>
                    update.mutateAsync({ ...env, id: j.id, enabled: j.enabled === false }),
                },
              copyAction("endpoint", t("cf.copy_endpoint"), j.endpoint ?? ""),
              c.remove &&
                c.manages(j.integration_id) && {
                  id: "delete",
                  label: t("settings.delete"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDeleting(j),
                },
            ]}
            empty={
              <EmptyState
                title={t("cf.no_jobs")}
                firstRun
                action={
                  c.mint && <Button onClick={() => onCreating(true)}>{t("cf.new_job")}</Button>
                }
              />
            }
          />
        )}
      </Section>
      {c.install && c.admin && <UnmanagedJobs c={c} />}
      <JobSheet
        c={c}
        job={rows?.find((j) => j.id === open) ?? null}
        onClose={() => setOpen(null)}
      />
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("cf.delete_job_title", { name: datasetLabel(deleting?.dataset ?? "") })}
        description={t(deleting?.mode === "api" ? "cf.delete_job_api" : "cf.delete_job_paste")}
        confirmLabel={t("settings.delete")}
        destructive
        onConfirm={() => remove.mutate({ ...env, id: deleting?.id })}
      />
      <JobDialog
        org={c.org}
        envId={c.env.id}
        conn={c.admin ? c.conn : null}
        open={creating}
        onOpenChange={onCreating}
      />
    </>
  );
}

function UnmanagedJobs({ c }: { c: CfContext }) {
  const q = useOpQuery<JobsPage>("cloudflare_logpush.list", {
    env_id: c.env.id,
    integration: c.install?.id,
    limit: 200,
  });
  const adopt = useSave("cloudflare_logpush.adopt", undefined, t("cf.adopted"));
  const rows = (q.data?.unmanaged ?? []).filter((u) => u.supported);
  if (rows.length === 0) return null;
  return (
    <Section title={t("cf.unmanaged_jobs")} variant="bare">
      <DataGrid
        id="cloudflare-unmanaged-jobs"
        label={t("cf.unmanaged_jobs")}
        lines={2}
        controls={false}
        columns={[
          {
            id: "dataset",
            header: t("cf.dataset"),
            className: "min-w-48",
            cell: (u) => (
              <TwoLine
                primary={datasetLabel(u.dataset ?? "")}
                secondary={u.name || u.cloudflare_job_id}
              />
            ),
          },
          {
            id: "place",
            header: t("cf.read_from"),
            title: (u) => u.scope_name ?? u.scope_id,
            cell: (u) => u.scope_name || u.scope_id,
          },
          {
            id: "adopt",
            header: "",
            label: t("cf.adopt"),
            sticky: true,
            hideable: false,
            className: "w-28 text-end",
            cell: (u) =>
              c.mint && (
                <ConfirmButton
                  label={t("cf.adopt")}
                  ariaLabel={t("cf.adopt_name", { name: u.name || datasetLabel(u.dataset ?? "") })}
                  title={t("cf.adopt_title", { name: u.name || datasetLabel(u.dataset ?? "") })}
                  description={t("cf.adopt_job_body")}
                  variant="outline"
                  size="xs"
                  pending={
                    adopt.isPending && adopt.variables?.cloudflare_job_id === u.cloudflare_job_id
                  }
                  onConfirm={() =>
                    adopt.mutate({
                      env_id: c.env.id,
                      integration: c.install?.id,
                      cloudflare_job_id: u.cloudflare_job_id,
                      scope: u.scope,
                      scope_id: u.scope_id,
                    })
                  }
                />
              ),
          },
        ]}
        rows={rows}
        rowKey={(u) => `${u.scope_id}/${u.cloudflare_job_id}`}
      />
    </Section>
  );
}

const GROUPS = ["workers", "waf", "dns", "cache", "page_rules", "logpush"] as const;

function JobSheet({ c, job, onClose }: { c: CfContext; job: Job | null; onClose: () => void }) {
  const [last, setLast] = useState(job);
  if (job && job !== last) setLast(job);
  return (
    <Sheet open={!!job} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        {last && (
          <>
            <SheetHeader>
              <SheetTitle>{datasetLabel(last.dataset ?? "")}</SheetTitle>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              <JobDetail key={last.id} c={c} j={last} />
            </SheetBody>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}

function JobDetail({ c, j }: { c: CfContext; j: Job }) {
  const input = { env_id: c.env.id, id: j.id };
  const mine = c.manages(j.integration_id);
  const [issued, setIssued] = useState<Issued | null>(null);
  const save = useSave("cloudflare_logpush.update");
  const rotate = useSave<Issued>(
    "cloudflare_logpush.rotate_key",
    // by hand: the new destination has to be entered at Cloudflare, and it is shown this once
    (r) => r.destination_conf && setIssued(r),
    t(j.mode === "api" ? "cf.key_rotated_api" : "cf.key_rotated"),
  );
  const cf = j.cloudflare ?? {};
  const n = j.counters ?? {};
  const wrong = ["silent", "failing"].includes(j.delivery?.state ?? "");
  const fields: FieldSpec[] = [
    { name: "enabled", label: t("cf.job_enabled"), kind: "bool" },
    {
      name: "sample_rate",
      label: t("cf.keep_share_ratio"),
      kind: "number",
      min: 0,
      max: 1,
      step: "any",
      required: true,
      help: t("cf.job_sample_hint"),
    },
    {
      name: "silence_after_s",
      label: t("cf.silence_after"),
      kind: "number",
      min: 0,
      nullable: true,
      help: t("cf.job_silence_hint"),
    },
    ...(j.dataset === "http_requests"
      ? [
          {
            name: "edge_mode",
            label: t("cf.edge_mode"),
            kind: "select" as const,
            options: [
              { value: "errors", label: t("cf.edge_errors") },
              { value: "all", label: t("cf.edge_all") },
            ],
          },
        ]
      : []),
    ...(j.dataset?.startsWith("audit_logs")
      ? [
          {
            name: "annotate",
            label: t("cf.annotate"),
            kind: "multi" as const,
            options: GROUPS.map((g) => ({
              value: g,
              label: t(`cf.annotate_${g}` as MessageKey),
            })),
          },
        ]
      : []),
    {
      name: "filter",
      label: t("cf.filter"),
      kind: "json",
      nullable: true,
      help: t("cf.filter_hint"),
    },
  ];
  return (
    <>
      {wrong && j.delivery?.reason && (
        <Alert variant={j.delivery.state === "failing" ? "error" : "warning"}>
          <AlertTitle>{j.delivery.reason}</AlertTitle>
        </Alert>
      )}
      <Section title={t("cf.delivery")}>
        <Facts
          items={[
            [t("cf.status"), <DeliveryBadge key="s" delivery={j.delivery} />],
            [t("cf.read_from"), j.scope_name || j.scope_id || "—"],
            [t("cf.ket_received"), <Ago key="k" at={j.last_delivery_at} />],
            ...(j.last_error ? [[t("cf.ket_error"), j.last_error] as [string, string]] : []),
            ...(j.mode === "api"
              ? ([
                  [t("cf.cloudflare_sent"), <Ago key="c" at={cf.last_complete} />],
                  ...(cf.last_error || cf.error
                    ? [[t("cf.cloudflare_error"), cf.last_error || cf.error]]
                    : []),
                ] as [string, React.ReactNode][])
              : []),
            [t("cf.records"), formatNumber(n.items ?? 0)],
            [t("cf.data"), fmtBytes(n.bytes ?? 0)],
          ]}
        />
      </Section>
      <Section title={t("cf.key")}>
        <div className="flex min-h-7 flex-wrap items-center justify-between gap-3">
          <span className="font-mono text-mono">{j.key_prefix ?? "ket_sk_"}…</span>
          {c.mint && mine && (
            <ConfirmButton
              label={t("cf.new_key")}
              title={t("cf.new_key_title", { name: datasetLabel(j.dataset ?? "") })}
              description={t(j.mode === "api" ? "cf.new_key_api_body" : "cf.new_key_job_body")}
              variant="outline"
              pending={rotate.isPending}
              onConfirm={() => rotate.mutate(input)}
            />
          )}
        </div>
      </Section>
      <Section title={t("cf.settings")} variant="flush">
        <SettingsForm
          key={j.updated_at}
          disabled={!c.write || !mine}
          fields={fields}
          value={{ ...j, enabled: j.enabled !== false }}
          pending={save.isPending}
          onSave={(changes) => save.mutate({ ...input, ...changes })}
        />
      </Section>
      <Disclosure title={t("cf.fields_n", { n: formatNumber(j.fields?.length ?? 0) })}>
        <p className="break-words font-mono text-mono text-muted-foreground">
          {(j.fields ?? []).join(", ")}
        </p>
      </Disclosure>
      <Dialog open={!!issued} onOpenChange={(o) => !o && setIssued(null)}>
        <DialogPopup size="lg">
          <DialogHeader>
            <DialogTitle>{t("cf.new_key")}</DialogTitle>
          </DialogHeader>
          {issued && <PastedJob job={issued} onDone={() => setIssued(null)} />}
        </DialogPopup>
      </Dialog>
    </>
  );
}
