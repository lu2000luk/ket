// Export screens (08 §2.5 `/exports`): scheduled warehouse destinations (S3/R2/MinIO, GCS, Azure, HTTP) with
// test, pause/resume, backfill and the run log (retry, cancel); ad-hoc SQL exports with download and cancel.

import type { Schemas } from "@ket/api";
import { Link, useNavigate } from "@tanstack/react-router";
import { DatabaseZap, Download, Plus, RotateCcw, X } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { Panel } from "@/components/page";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useApi, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import type { SqlSchema } from "@/lib/sql";
import { toast } from "@/lib/toast";
import {
  Ago,
  ConfirmButton,
  ConfirmDialog,
  DangerMenu,
  type FieldSpec,
  Section,
  SettingsForm,
  SettingsPage,
  StatusBadge,
  useSave,
  when,
} from "./kit";

const opts = (values: string[]) => values.map((v) => ({ value: v, label: v }));

const TABLES = [
  "events",
  "feedback",
  "ai_requests",
  "crash_occurrences",
  "users",
  "sessions",
  "user_properties_latest",
  "group_properties_latest",
  "flag_exposures",
  "heatmap_points",
];

const destinationFields = (create: boolean): FieldSpec[] => [
  ...(create
    ? [
        {
          name: "kind",
          label: t("exports.kind"),
          kind: "select" as const,
          options: kindOptions("export"),
        },
      ]
    : []),
  {
    name: "url",
    label: t("exports.url"),
    kind: "text",
    required: create,
    help: t("exports.url_help"),
  },
  { name: "description", label: t("settings.description"), kind: "text", optional: true },
  {
    name: "interval",
    label: t("exports.interval"),
    kind: "select",
    options: opts(["hour", "day"]),
  },
  {
    name: "format",
    label: t("exports.format"),
    kind: "select",
    options: opts(["parquet", "csv", "jsonl"]),
  },
  {
    name: "compression",
    label: t("exports.compression"),
    kind: "select",
    options: opts(["zstd", "gzip", "none"]),
  },
  {
    name: "tables",
    label: t("exports.tables"),
    kind: "lines",
    help: t("exports.tables_help", { tables: TABLES.join(", ") }),
  },
  {
    name: "path_template",
    optional: true,
    label: t("exports.path_template"),
    kind: "text",
    help: t("exports.path_help"),
  },
  { name: "region", label: t("exports.region"), kind: "text" },
  { name: "access_key_id", label: t("exports.access_key_id"), kind: "text" },
  { name: "secret_access_key", label: t("exports.secret_access_key"), kind: "secret" },
  {
    name: "columns",
    label: t("exports.columns"),
    kind: "json",
    help: t("exports.columns_help"),
    optional: true,
  },
  {
    name: "filters",
    label: t("exports.filters"),
    kind: "json",
    help: t("exports.filters_help"),
    optional: true,
  },
  ...(create
    ? [
        {
          name: "start_at",
          optional: true,
          label: t("exports.start_at"),
          kind: "text" as const,
          help: t("exports.start_at_help"),
        },
      ]
    : []),
];

type Dest = Schemas["ExportDestination"];

const host = (url: string | undefined) => url?.replace(/^[a-z0-9]+:\/\//i, "") ?? "";

export function Destinations({
  envId,
  base,
  canWrite,
}: {
  envId: string;
  base: string;
  canWrite: boolean;
}) {
  const navigate = useNavigate();
  const q = useOpPages<Schemas["ExportDestinationsListOutput"]>("export_destinations.list", {
    env_id: envId,
    limit: 200,
  });
  const [open, setOpen] = useState(false);
  const create = useSave("export_destinations.create", () => setOpen(false));
  const columns: Column<Dest>[] = [
    {
      id: "url",
      header: t("exports.url"),
      title: (x) => x.url,
      className: "min-w-48",
      cell: (x) => (
        <span className="flex min-w-0 flex-col">
          <Link
            className="truncate rounded-sm font-mono font-normal text-mono outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
            to={`${base}/${x.id}` as "/"}
          >
            {host(x.url)}
          </Link>
          {x.description && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {x.description}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "status",
      header: t("settings.status"),
      cell: (x) =>
        x.enabled ? (
          <Status status="active" label={t("exports.active")} />
        ) : (
          <Status status="paused" label={t("exports.paused")} />
        ),
    },
    {
      id: "schedule",
      header: t("exports.schedule"),
      cell: (x) => (
        <span className="inline-flex min-w-0 items-center gap-1">
          <KindLabel set="export" value={x.kind} />
          <span>
            {x.kind && "· "}
            {[x.interval, x.format].filter(Boolean).join(" · ")}
          </span>
        </span>
      ),
    },
    {
      id: "tables",
      header: t("exports.tables"),
      title: (x) => (x.tables ?? []).join(", "),
      className: "max-w-60",
      cell: (x) => <span className="font-mono text-mono">{(x.tables ?? []).join(", ")}</span>,
    },
    {
      id: "next",
      header: t("exports.next_window"),
      cell: (x) => (x.enabled ? <Ago at={x.next_window_at} /> : "—"),
    },
  ];
  return (
    <Section
      variant="bare"
      title={t("exports.destinations")}
      actions={
        canWrite && (
          <Button onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("exports.add_destination")}
          </Button>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="export-destinations"
          label={t("exports.destinations")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.destinations ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(x) => x.id ?? ""}
          controls={false}
          onOpen={(x) => void navigate({ href: `${base}/${x.id}` })}
          empty={
            <EmptyState
              icon={<DatabaseZap aria-hidden />}
              title={t("exports.none")}
              description={t("exports.none_body")}
            />
          }
        />
      )}
      <Sheet open={open} onOpenChange={setOpen}>
        <SheetPopup className="[--sheet-w:36rem]">
          <SheetHeader>
            <SheetTitle>{t("exports.add_destination")}</SheetTitle>
            <SheetDescription>{t("exports.add_body")}</SheetDescription>
          </SheetHeader>
          <SheetBody>
            <SettingsForm
              layout="plain"
              value={{ kind: "s3", interval: "hour", format: "parquet", compression: "zstd" }}
              fields={destinationFields(true)}
              saveLabel={t("settings.create")}
              pending={create.isPending}
              onSave={(c) =>
                create.mutate({
                  env_id: envId,
                  kind: "s3",
                  interval: "hour",
                  tables: ["events"],
                  ...c,
                })
              }
            />
          </SheetBody>
        </SheetPopup>
      </Sheet>
    </Section>
  );
}

export function DestinationDetail({
  envId,
  id,
  back,
  canWrite,
}: {
  envId: string;
  id: string;
  back: string;
  canWrite: boolean;
}) {
  const input = { env_id: envId, id };
  const navigate = useNavigate();
  const q = useOpQuery<Dest>("export_destinations.get", input);
  const update = useSave("export_destinations.update");
  const pause = useSave("export_destinations.pause");
  const resume = useSave("export_destinations.resume");
  // test and backfill show their result inline, so no "Saved" toast
  const test = useSave<Schemas["ExportDestinationsTestOutput"]>(
    "export_destinations.test",
    undefined,
    null,
  );
  const remove = useSave("export_destinations.delete", () => void navigate({ href: back }));
  const backfill = useSave<Schemas["ExportsBackfillOutput"]>("exports.backfill", undefined, null);
  // the backfill window waiting for its confirm (an egress Op)
  const [pendingBackfill, setPendingBackfill] = useState<Record<string, unknown> | null>(null);
  if (q.isPending) return <PageSkeleton />;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const d = q.data;
  return (
    <SettingsPage
      title={<span className="break-all font-mono">{host(d.url) || id}</span>}
      description={d.description ?? (d.enabled ? undefined : t("exports.paused_body"))}
      breadcrumb={[{ label: t("nav.exports"), href: back }, { label: t("exports.destination") }]}
      meta={
        <>
          {d.enabled ? (
            <Status status="active" label={t("exports.active")} />
          ) : (
            <Status status="paused" label={t("exports.paused")} />
          )}
          <span className="inline-flex items-center gap-1">
            <KindLabel set="export" value={d.kind} /> · {d.interval} · {d.format}
          </span>
          {d.enabled && d.next_window_at && (
            <span>{t("exports.next_at", { at: when(d.next_window_at) })}</span>
          )}
        </>
      }
      actions={
        canWrite && (
          <>
            <ConfirmButton
              size="default"
              variant="outline"
              label={t("exports.test")}
              title={t("exports.test_title")}
              description={t("exports.test_body")}
              confirmLabel={t("exports.test")}
              pending={test.isPending}
              onConfirm={() => test.mutate(input)}
            />
            {d.enabled ? (
              <Button
                variant="outline"
                loading={pause.isPending}
                onClick={() => pause.mutate(input)}
              >
                {t("exports.pause")}
              </Button>
            ) : (
              <>
                <Button loading={resume.isPending} onClick={() => resume.mutate(input)}>
                  {t("exports.resume")}
                </Button>
                <Button
                  variant="outline"
                  loading={resume.isPending}
                  onClick={() => resume.mutate({ ...input, skip_paused: true })}
                >
                  {t("exports.resume_skip")}
                </Button>
              </>
            )}
            <DangerMenu
              label={t("settings.delete")}
              title={t("exports.delete_title")}
              description={t("exports.delete_body")}
              pending={remove.isPending}
              onConfirm={() => remove.mutate(input)}
            />
          </>
        )
      }
    >
      {test.data && (
        <Panel role="status" className="flex flex-wrap items-center gap-2 p-3 text-body">
          <StatusBadge status={test.data.ok ? "ok" : "failed"} />
          {test.data.ok
            ? t("exports.test_ok", { ms: test.data.latency_ms ?? 0 })
            : (test.data.error ?? "")}
        </Panel>
      )}
      <Runs envId={envId} destinationId={id} canWrite={canWrite} />
      <Section title={t("settings.general")}>
        <SettingsForm
          key={JSON.stringify(d)}
          value={d}
          fields={destinationFields(false)}
          disabled={!canWrite}
          pending={update.isPending}
          onSave={(c) => update.mutate({ ...input, ...c })}
        />
      </Section>
      {canWrite && (
        <Section title={t("exports.backfill")} description={t("exports.backfill_body")}>
          <SettingsForm
            value={{}}
            saveLabel={t("exports.queue_backfill")}
            pending={backfill.isPending}
            hint={
              backfill.data &&
              t("exports.backfill_result", {
                created: backfill.data.created ?? 0,
                requeued: backfill.data.requeued ?? 0,
                skipped: backfill.data.skipped ?? 0,
              })
            }
            fields={[
              {
                name: "from",
                label: t("exports.from"),
                kind: "text",
                required: true,
                placeholder: "2026-11-01T00:00:00Z",
              },
              {
                name: "to",
                label: t("exports.to"),
                kind: "text",
                required: true,
                placeholder: "2026-11-08T00:00:00Z",
              },
              { name: "rerun", label: t("exports.rerun"), kind: "bool" },
            ]}
            onSave={(c) => setPendingBackfill(c)}
          />
          <ConfirmDialog
            open={pendingBackfill !== null}
            onOpenChange={(o) => !o && setPendingBackfill(null)}
            destructive={false}
            title={t("exports.backfill_confirm_title")}
            description={t("exports.backfill_confirm_body", {
              from: String(pendingBackfill?.from ?? ""),
              to: String(pendingBackfill?.to ?? ""),
            })}
            confirmLabel={t("exports.queue_backfill")}
            onConfirm={() => {
              backfill.mutate({ ...input, ...pendingBackfill });
              setPendingBackfill(null);
            }}
          />
        </Section>
      )}
    </SettingsPage>
  );
}

type Run = NonNullable<Schemas["ExportsListOutput"]["runs"]>[number];

function Runs({
  envId,
  destinationId,
  canWrite,
}: {
  envId: string;
  destinationId: string;
  canWrite: boolean;
}) {
  const q = useOpPages<Schemas["ExportsListOutput"]>(
    "exports.list",
    { env_id: envId, destination_id: destinationId, limit: 100 },
    { staleTime: 0 },
  );
  const retry = useSave("exports.retry", undefined, t("settings.queued"));
  const cancel = useSave("exports.cancel", undefined, t("settings.done"));
  const columns: Column<Run>[] = [
    {
      id: "window",
      header: t("exports.window"),
      className: "min-w-96",
      cell: (r) => (
        <span className="flex items-center gap-2">
          <span className="tabular-nums">
            {when(r.window_start)} – {when(r.window_end)}
          </span>
          {r.backfill && <Status tone="neutral" label={t("exports.backfill")} />}
        </span>
      ),
    },
    {
      id: "status",
      header: t("settings.status"),
      title: (r) => r.error ?? undefined,
      cell: (r) => (
        <span className="flex min-w-0 items-center gap-2">
          <StatusBadge status={r.status} />
          {r.error && <span className="truncate text-meta text-muted-foreground">{r.error}</span>}
        </span>
      ),
      className: "max-w-80",
    },
    {
      id: "attempts",
      header: t("webhooks.attempts"),
      numeric: true,
      cell: (r) => formatNumber(r.attempts ?? 0),
    },
    { id: "finished", header: t("exports.finished"), cell: (r) => <Ago at={r.finished_at} /> },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      className: "w-24 text-end",
      cell: (r) =>
        canWrite && (r.status === "failed" || r.status === "cancelled") ? (
          <Button
            size="sm"
            variant="outline"
            aria-label={t("exports.retry_label", { id: r.id ?? "" })}
            loading={retry.isPending && retry.variables?.id === r.id}
            onClick={() => retry.mutate({ env_id: envId, id: r.id })}
          >
            {t("exports.retry")}
          </Button>
        ) : canWrite && (r.status === "pending" || r.status === "running") ? (
          <Button
            size="sm"
            variant="ghost"
            aria-label={t("exports.cancel_label", { id: r.id ?? "" })}
            loading={cancel.isPending && cancel.variables?.id === r.id}
            onClick={() => cancel.mutate({ env_id: envId, id: r.id })}
          >
            {t("common.cancel")}
          </Button>
        ) : null,
    },
  ];
  return (
    <Section variant="bare" title={t("exports.runs")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="export-runs"
          label={t("exports.runs")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.runs ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(r) => r.id ?? ""}
          rowActions={(r) => [
            canWrite &&
              (r.status === "failed" || r.status === "cancelled") && {
                id: "retry",
                label: t("exports.retry"),
                icon: <RotateCcw aria-hidden />,
                onSelect: () => retry.mutate({ env_id: envId, id: r.id }),
              },
            canWrite &&
              (r.status === "pending" || r.status === "running") && {
                id: "cancel",
                label: t("common.cancel"),
                icon: <X aria-hidden />,
                onSelect: () => cancel.mutate({ env_id: envId, id: r.id }),
              },
          ]}
          maxHeight="32rem"
          empty={<EmptyState title={t("exports.no_runs")} />}
        />
      )}
    </Section>
  );
}

type Adhoc = NonNullable<Schemas["ExportsListAdhocOutput"]["exports"]>[number];

export function AdhocExports({ envId, canWrite }: { envId: string; canWrite: boolean }) {
  const api = useApi();
  const q = useOpPages<Schemas["ExportsListAdhocOutput"]>(
    "exports.list_adhoc",
    { env_id: envId, limit: 100 },
    { staleTime: 0 },
  );
  // views and columns for the SQL field's completion
  const schema = useOpQuery<SqlSchema>(
    "sql.schema",
    { env_id: envId },
    { enabled: canWrite, staleTime: 5 * 60_000 },
  );
  const create = useSave("exports.create", undefined, t("settings.queued"));
  const cancel = useSave("exports.cancel_adhoc", undefined, t("settings.done"));
  async function download(id: string) {
    try {
      const r = await api.op<Schemas["ExportsDownloadOutput"]>("exports.download", {
        env_id: envId,
        id,
      });
      if (r.url) globalThis.location.assign(r.url);
    } catch (e) {
      toast.error(e);
    }
  }
  const columns: Column<Adhoc>[] = [
    {
      id: "file",
      header: t("exports.filename"),
      title: (x) => `${x.filename}.${x.format}`,
      cell: (x) => (
        <span className="font-mono font-normal text-mono">
          {x.filename}.{x.format}
        </span>
      ),
    },
    {
      id: "status",
      header: t("settings.status"),
      title: (x) => x.error ?? undefined,
      cell: (x) => <StatusBadge status={x.expired ? "expired" : x.status} />,
    },
    {
      id: "rows",
      header: t("exports.rows"),
      numeric: true,
      cell: (x) => (x.rows == null ? "—" : formatNumber(x.rows)),
    },
    { id: "created", header: t("settings.created"), cell: (x) => <Ago at={x.created_at} /> },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      className: "w-28 text-end",
      cell: (x) =>
        x.status === "succeeded" && !x.expired ? (
          <Button
            size="sm"
            variant="outline"
            aria-label={t("exports.download_label", { name: `${x.filename}.${x.format}` })}
            onClick={() => x.id && void download(x.id)}
          >
            <Download aria-hidden />
            {t("exports.download")}
          </Button>
        ) : canWrite && (x.status === "pending" || x.status === "running") ? (
          <Button
            size="sm"
            variant="ghost"
            aria-label={t("exports.cancel_label", { id: x.id ?? "" })}
            loading={cancel.isPending && cancel.variables?.id === x.id}
            onClick={() => cancel.mutate({ env_id: envId, id: x.id })}
          >
            {t("common.cancel")}
          </Button>
        ) : null,
    },
  ];
  return (
    <Section variant="bare" title={t("exports.adhoc")}>
      {canWrite && (
        <Panel>
          <SettingsForm
            value={{ format: "csv" }}
            saveLabel={t("exports.run_export")}
            pending={create.isPending}
            hint={t("exports.adhoc_hint")}
            fields={[
              {
                name: "query",
                label: t("exports.sql"),
                kind: "sql",
                schema: schema.data,
                agent: {
                  label: t("agent.target_export"),
                  purpose: "ad-hoc export",
                  // the export runs through sql.query without a dialect: its default
                  dialect: "ketql",
                  prompt: t("agent.prompt_export"),
                },
              },
              {
                name: "format",
                label: t("exports.format"),
                kind: "select",
                options: opts(["csv", "jsonl", "parquet"]),
              },
              { name: "filename", label: t("exports.filename"), kind: "text", optional: true },
            ]}
            onSave={({ query, format, filename }) =>
              create.mutate({
                env_id: envId,
                format: format ?? "csv",
                ...(filename ? { filename } : {}),
                source: { kind: "sql", query },
              })
            }
          />
        </Panel>
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="adhoc-exports"
          label={t("exports.adhoc")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.exports ?? [])}
          paging={q}
          loading={q.isPending}
          rowKey={(x) => x.id ?? ""}
          rowActions={(x) => [
            x.status === "succeeded" &&
              !x.expired && {
                id: "download",
                label: t("exports.download"),
                icon: <Download aria-hidden />,
                onSelect: () => x.id && void download(x.id),
              },
            canWrite &&
              (x.status === "pending" || x.status === "running") && {
                id: "cancel",
                label: t("common.cancel"),
                icon: <X aria-hidden />,
                onSelect: () => cancel.mutate({ env_id: envId, id: x.id }),
              },
          ]}
          controls={false}
          empty={<EmptyState title={t("exports.no_adhoc")} />}
        />
      )}
    </Section>
  );
}
