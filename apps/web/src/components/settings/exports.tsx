// Export screens (08 §2.5 `/exports`): scheduled warehouse destinations (S3/R2/MinIO, GCS, Azure, HTTP) with
// test, pause/resume, backfill and the run log (retry, cancel); ad-hoc SQL exports with download and cancel.
import type { Schemas } from "@ket/api";
import { Link, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import {
  ConfirmButton,
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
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
          options: opts(["s3", "gcs", "azure", "http"]),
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

export function Destinations({
  envId,
  base,
  canWrite,
}: {
  envId: string;
  base: string;
  canWrite: boolean;
}) {
  const q = useOpQuery<Schemas["ExportDestinationsListOutput"]>("export_destinations.list", {
    env_id: envId,
    limit: 200,
  });
  const [open, setOpen] = useState(false);
  const create = useSave("export_destinations.create", () => setOpen(false));
  return (
    <Section
      title={t("exports.destinations")}
      actions={
        canWrite && <Button onClick={() => setOpen(true)}>{t("exports.add_destination")}</Button>
      }
    >
      <Loaded q={q}>
        {(d) =>
          (d.destinations ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("exports.none")}</p>
          ) : (
            <Table aria-label={t("exports.destinations")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("exports.url")}</TableHead>
                  <TableHead>{t("exports.kind")}</TableHead>
                  <TableHead>{t("exports.interval")}</TableHead>
                  <TableHead>{t("exports.tables")}</TableHead>
                  <TableHead>{t("exports.next_window")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.destinations ?? []).map((x) => (
                  <TableRow key={x.id}>
                    <TableCell className="max-w-80 truncate" title={x.url}>
                      <Link className="font-mono text-xs underline" to={`${base}/${x.id}` as "/"}>
                        {x.url}
                      </Link>
                      {!x.enabled && (
                        <Badge variant="outline" className="ms-2">
                          {t("exports.paused")}
                        </Badge>
                      )}
                    </TableCell>
                    <TableCell>{x.kind}</TableCell>
                    <TableCell>
                      {x.interval} · {x.format}
                    </TableCell>
                    <TableCell className="text-xs">{(x.tables ?? []).join(", ")}</TableCell>
                    <TableCell>{when(x.next_window_at)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>{t("exports.add_destination")}</DialogTitle>
            <DialogDescription>{t("exports.add_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <SettingsForm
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
          </DialogPanel>
        </DialogPopup>
      </Dialog>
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
  const q = useOpQuery<Schemas["ExportDestination"]>("export_destinations.get", input);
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
  return (
    <Loaded q={q}>
      {(d) => (
        <>
          <Section
            title={d.url ?? id}
            description={d.enabled ? undefined : t("exports.paused_body")}
            actions={
              canWrite && (
                <div className="flex flex-wrap gap-2">
                  <ConfirmButton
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
                      size="sm"
                      variant="outline"
                      loading={pause.isPending}
                      onClick={() => pause.mutate(input)}
                    >
                      {t("exports.pause")}
                    </Button>
                  ) : (
                    <>
                      <Button
                        size="sm"
                        variant="outline"
                        loading={resume.isPending}
                        onClick={() => resume.mutate(input)}
                      >
                        {t("exports.resume")}
                      </Button>
                      <Button
                        size="sm"
                        variant="outline"
                        loading={resume.isPending}
                        onClick={() => resume.mutate({ ...input, skip_paused: true })}
                      >
                        {t("exports.resume_skip")}
                      </Button>
                    </>
                  )}
                  <ConfirmButton
                    label={t("settings.delete")}
                    title={t("exports.delete_title")}
                    description={t("exports.delete_body")}
                    pending={remove.isPending}
                    onConfirm={() => remove.mutate(input)}
                  />
                </div>
              )
            }
          >
            {test.data && (
              <p role="status" className="mb-4 text-sm">
                <StatusBadge status={test.data.ok ? "ok" : "failed"} />{" "}
                {test.data.ok
                  ? t("exports.test_ok", { ms: test.data.latency_ms ?? 0 })
                  : (test.data.error ?? "")}
              </p>
            )}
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
                  { name: "rerun", label: t("exports.rerun"), kind: "bool", optional: true },
                ]}
                onSave={(c) => setPendingBackfill(c)}
              />
              <AlertDialog
                open={pendingBackfill !== null}
                onOpenChange={(o) => !o && setPendingBackfill(null)}
              >
                <AlertDialogPopup>
                  <AlertDialogHeader>
                    <AlertDialogTitle>{t("exports.backfill_confirm_title")}</AlertDialogTitle>
                    <AlertDialogDescription>
                      {t("exports.backfill_confirm_body", {
                        from: String(pendingBackfill?.from ?? ""),
                        to: String(pendingBackfill?.to ?? ""),
                      })}
                    </AlertDialogDescription>
                  </AlertDialogHeader>
                  <AlertDialogFooter>
                    <AlertDialogClose render={<Button variant="outline" />}>
                      {t("common.cancel")}
                    </AlertDialogClose>
                    <Button
                      onClick={() => {
                        backfill.mutate({ ...input, ...pendingBackfill });
                        setPendingBackfill(null);
                      }}
                    >
                      {t("exports.queue_backfill")}
                    </Button>
                  </AlertDialogFooter>
                </AlertDialogPopup>
              </AlertDialog>
              {backfill.data && (
                <p role="status" className="mt-4 text-sm">
                  {t("exports.backfill_result", {
                    created: backfill.data.created ?? 0,
                    requeued: backfill.data.requeued ?? 0,
                    skipped: backfill.data.skipped ?? 0,
                  })}
                </p>
              )}
            </Section>
          )}
          <Runs envId={envId} destinationId={id} canWrite={canWrite} />
        </>
      )}
    </Loaded>
  );
}

function Runs({
  envId,
  destinationId,
  canWrite,
}: {
  envId: string;
  destinationId: string;
  canWrite: boolean;
}) {
  const q = useOpQuery<Schemas["ExportsListOutput"]>(
    "exports.list",
    { env_id: envId, destination_id: destinationId, limit: 100 },
    { staleTime: 0 },
  );
  const retry = useSave("exports.retry", undefined, t("settings.queued"));
  const cancel = useSave("exports.cancel", undefined, t("settings.done"));
  return (
    <Section title={t("exports.runs")}>
      <Loaded q={q}>
        {(d) =>
          (d.runs ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("exports.no_runs")}</p>
          ) : (
            <Table aria-label={t("exports.runs")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("exports.window")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                  <TableHead>{t("webhooks.attempts")}</TableHead>
                  <TableHead>{t("exports.finished")}</TableHead>
                  <TableHead>
                    <span className="sr-only">{t("security.actions")}</span>
                  </TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.runs ?? []).map((r) => (
                  <TableRow key={r.id}>
                    <TableCell>
                      {when(r.window_start)} – {when(r.window_end)}
                      {r.backfill && (
                        <Badge variant="outline" className="ms-2">
                          {t("exports.backfill")}
                        </Badge>
                      )}
                    </TableCell>
                    <TableCell>
                      <StatusBadge status={r.status} />
                      {r.error && <span className="ms-2 text-xs">{r.error}</span>}
                    </TableCell>
                    <TableCell className="tabular-nums">{r.attempts ?? 0}</TableCell>
                    <TableCell>{when(r.finished_at)}</TableCell>
                    <TableCell className="text-end">
                      {canWrite && (r.status === "failed" || r.status === "cancelled") && (
                        <Button
                          size="sm"
                          variant="outline"
                          aria-label={t("exports.retry_label", { id: r.id ?? "" })}
                          loading={retry.isPending && retry.variables?.id === r.id}
                          onClick={() => retry.mutate({ env_id: envId, id: r.id })}
                        >
                          {t("exports.retry")}
                        </Button>
                      )}
                      {canWrite && (r.status === "pending" || r.status === "running") && (
                        <Button
                          size="sm"
                          variant="outline"
                          aria-label={t("exports.cancel_label", { id: r.id ?? "" })}
                          loading={cancel.isPending && cancel.variables?.id === r.id}
                          onClick={() => cancel.mutate({ env_id: envId, id: r.id })}
                        >
                          {t("common.cancel")}
                        </Button>
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
    </Section>
  );
}

export function AdhocExports({ envId, canWrite }: { envId: string; canWrite: boolean }) {
  const api = useApi();
  const q = useOpQuery<Schemas["ExportsListAdhocOutput"]>(
    "exports.list_adhoc",
    { env_id: envId, limit: 100 },
    { staleTime: 0 },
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
  return (
    <Section title={t("exports.adhoc")} description={t("exports.adhoc_body")}>
      {canWrite && (
        <div className="mb-4">
          <SettingsForm
            value={{ format: "csv" }}
            saveLabel={t("exports.run_export")}
            pending={create.isPending}
            fields={[
              {
                name: "query",
                label: t("exports.sql"),
                kind: "textarea",
                required: true,
                placeholder: "SELECT event, count() FROM events GROUP BY event",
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
        </div>
      )}
      <Loaded q={q}>
        {(d) =>
          (d.exports ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("exports.no_adhoc")}</p>
          ) : (
            <Table aria-label={t("exports.adhoc")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("exports.filename")}</TableHead>
                  <TableHead>{t("settings.status")}</TableHead>
                  <TableHead>{t("exports.rows")}</TableHead>
                  <TableHead>{t("settings.created")}</TableHead>
                  <TableHead>
                    <span className="sr-only">{t("security.actions")}</span>
                  </TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.exports ?? []).map((x) => (
                  <TableRow key={x.id}>
                    <TableCell
                      className="max-w-64 truncate font-mono text-xs"
                      title={`${x.filename}.${x.format}`}
                    >
                      {x.filename}.{x.format}
                    </TableCell>
                    <TableCell>
                      <StatusBadge status={x.expired ? "expired" : x.status} />
                      {x.error && <span className="ms-2 text-xs">{x.error}</span>}
                    </TableCell>
                    <TableCell className="tabular-nums">
                      {x.rows == null ? "—" : formatNumber(x.rows)}
                    </TableCell>
                    <TableCell>{when(x.created_at)}</TableCell>
                    <TableCell className="text-end">
                      {x.status === "succeeded" && !x.expired && (
                        <Button
                          size="sm"
                          variant="outline"
                          aria-label={t("exports.download_label", {
                            name: `${x.filename}.${x.format}`,
                          })}
                          onClick={() => x.id && void download(x.id)}
                        >
                          {t("exports.download")}
                        </Button>
                      )}
                      {canWrite && (x.status === "pending" || x.status === "running") && (
                        <Button
                          size="sm"
                          variant="outline"
                          aria-label={t("exports.cancel_label", { id: x.id ?? "" })}
                          loading={cancel.isPending && cancel.variables?.id === x.id}
                          onClick={() => cancel.mutate({ env_id: envId, id: x.id })}
                        >
                          {t("common.cancel")}
                        </Button>
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
    </Section>
  );
}
