// AI batches, files and video jobs (04 §24.9, §27, #142/#166): three views in `?view=`.
// - batches: status, progress (completed / failed of total), estimated or final cost, mode; a drawer with the
//   endpoint, model, input / output / error files and a cancel (ai_batches.list / get / cancel);
// - files: the env's AI files (filename, purpose, size, status, expiry), upload (ai_files.create, text or base64)
//   and delete (ai_files.list / create / delete);
// - videos: video generation jobs filtered by status, with progress, reserved estimate, cost, outputs, error and a
//   cancel that can drop stored outputs (ai_jobs.list / get / cancel).
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Upload } from "lucide-react";
import { useState } from "react";
import { Ago, Cost, Facts, Meter, Mono } from "@/components/ai-obs/parts";
import { Choice, Confirm, LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import { type AiFile, type Batch, fmtBytes, unixIso, type VideoJob } from "@/lib/ai-obs";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

type View = "batches" | "files" | "videos";
const VIEWS: View[] = ["batches", "files", "videos"];

export const Route = createFileRoute("/$org/$project/$env/ai/jobs")({
  validateSearch: (s: Record<string, unknown>) => {
    const out: { view?: View; status?: string; purpose?: string } = {};
    if (VIEWS.includes(s.view as View) && s.view !== "batches") out.view = s.view as View;
    if (typeof s.status === "string" && s.status) out.status = s.status;
    if (typeof s.purpose === "string" && s.purpose) out.purpose = s.purpose;
    return out;
  },
  component: JobsPage,
});

const BATCH_STATUSES = [
  "validating",
  "in_progress",
  "finalizing",
  "completed",
  "failed",
  "expired",
  "cancelling",
  "cancelled",
];
const JOB_STATUSES = ["queued", "in_progress", "completed", "failed", "cancelled", "expired"];
const PURPOSES = ["batch", "vision", "user_data", "assistants", "fine-tune", "evals"];
const BATCH_ACTIVE = new Set(["validating", "in_progress", "finalizing"]);
const JOB_ACTIVE = new Set(["queued", "in_progress"]);

function JobsPage() {
  const { project } = Route.useRouteContext();
  const { view = "batches" } = Route.useSearch();
  const navigate = useNavigate();
  const [upload, setUpload] = useState(false);
  return (
    <Page>
      <PageHeader
        title={t("aio.jobs_title")}
        actions={
          view === "files" &&
          can(project, "ai:write") && (
            <HideWhenEmpty>
              <Button onClick={() => setUpload(true)}>
                <Upload aria-hidden />
                {t("aio.upload_file")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <Tabs
        value={view}
        onValueChange={(v) =>
          void navigate({ to: ".", search: v === "batches" ? {} : { view: v as View } })
        }
      >
        <TabsList aria-label={t("aio.views")}>
          <TabsTab value="batches">{t("aio.batches")}</TabsTab>
          <TabsTab value="files">{t("aio.files")}</TabsTab>
          <TabsTab value="videos">{t("aio.videos")}</TabsTab>
        </TabsList>
      </Tabs>
      {view === "batches" && <Batches />}
      {view === "files" && <Files upload={upload} setUpload={setUpload} />}
      {view === "videos" && <Videos />}
    </Page>
  );
}

const statusFilter = (statuses: string[]) => [
  {
    key: "status",
    label: t("aio.status"),
    options: statuses.map((s) => ({ value: s, label: s.replace(/_/g, " ") })),
  },
];

// --- batches ---------------------------------------------------------------------------------------------------

function Batches() {
  const { env, project } = Route.useRouteContext();
  const [status] = useUrlFilter("status");
  const q = useOpPages<{ batches: Batch[]; next: string | null }>(
    "ai_batches.list",
    { env_id: env.id, limit: 50, ...(status ? { status } : {}) },
    { refetchInterval: 15_000 },
  );
  const rows = q.data?.pages.flatMap((p) => p.batches ?? []);
  const [picked, setOpen] = useState<Batch | null>(null);
  // the sheet follows the polled row, so status, progress and Cancel stay current
  const open = picked && (rows?.find((r) => r.id === picked.id) ?? picked);
  const [cancel, setCancel] = useState(false);
  const stop = useOpMutation<Batch>("ai_batches.cancel", {
    onSuccess: (b) => {
      setCancel(false);
      setOpen(b);
      toast.success(t("aio.batch_cancelling"));
    },
    onError: (e) => toast.error(e),
  });
  const columns: Column<Batch>[] = [
    {
      id: "id",
      header: t("aio.batch"),
      cell: (b) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <Mono className="max-w-full shrink-0">{b.id}</Mono>
          <span className="truncate font-normal text-meta text-muted-foreground">
            {b.endpoint} · {b.model ?? b.ket?.upstream_model ?? "—"}
          </span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("aio.status"),
      cell: (b) => <StatusBadge status={b.status} />,
      className: "w-32",
    },
    {
      id: "progress",
      header: t("aio.progress"),
      cell: (b) => (
        <span className="flex flex-col gap-0.5">
          <Meter
            value={(b.request_counts?.completed ?? 0) + (b.request_counts?.failed ?? 0)}
            total={b.request_counts?.total ?? 0}
            label={t("aio.progress")}
            className="w-40"
          />
          {(b.request_counts?.failed ?? 0) > 0 && (
            <span className="text-destructive-foreground text-meta tabular-nums">
              {t("aio.n_failed", { n: formatNumber(b.request_counts?.failed ?? 0) })}
            </span>
          )}
        </span>
      ),
      className: "w-48",
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (b) =>
        b.ket?.cost_micros != null ? (
          <Cost micros={b.ket.cost_micros} />
        ) : (
          <Tip label={t("aio.estimated")}>
            <span className="text-muted-foreground">
              ≈ <Cost micros={b.ket?.est_cost_micros} />
            </span>
          </Tip>
        ),
    },
    { id: "mode", header: t("aio.mode"), cell: (b) => b.ket?.mode ?? "—", defaultHidden: true },
    {
      id: "created",
      header: t("aio.created"),
      cell: (b) => <Ago iso={unixIso(b.created_at)} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-batches"
          label={t("aio.batches")}
          columns={columns}
          rows={rows}
          rowKey={(b) => b.id}
          loading={q.isPending}
          onOpen={setOpen}
          toolbar={<FilterBar filters={statusFilter(BATCH_STATUSES)} />}
          empty={
            status ? (
              <EmptyState variant="no-results" title={t("aio.none_with_status")} />
            ) : (
              <EmptyState
                title={t("aio.batches_empty")}
                description={t("aio.batches_empty_body")}
                action={
                  <code className="rounded-md border bg-muted px-2 py-1 font-mono text-mono">
                    POST /ai/v1/batches
                  </code>
                }
              />
            )
          }
          footer={<LoadMore q={q} />}
        />
      )}
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup side="right" className="[--sheet-w:32rem]">
          {open && (
            <>
              <SheetHeader>
                <SheetTitle className="flex items-center gap-2">
                  <Mono>{open.id}</Mono>
                  <StatusBadge status={open.status} />
                </SheetTitle>
                <SheetDescription>
                  {open.endpoint} · {open.model ?? open.ket?.upstream_model}
                </SheetDescription>
              </SheetHeader>
              <SheetBody className="flex flex-col gap-4">
                <Meter
                  value={(open.request_counts?.completed ?? 0) + (open.request_counts?.failed ?? 0)}
                  total={open.request_counts?.total ?? 0}
                  label={t("aio.progress")}
                />
                <Facts
                  items={[
                    [t("aio.completed"), formatNumber(open.request_counts?.completed ?? 0)],
                    [t("aio.failed"), formatNumber(open.request_counts?.failed ?? 0)],
                    [
                      t("aio.cost"),
                      open.ket?.cost_micros != null ? (
                        <Cost key="k266" micros={open.ket.cost_micros} />
                      ) : null,
                    ],
                    [t("aio.est_cost"), <Cost key="e" micros={open.ket?.est_cost_micros} />],
                    [t("aio.mode"), open.ket?.mode ?? null],
                    [
                      t("aio.input_file"),
                      open.input_file_id ? <Mono key="k272">{open.input_file_id}</Mono> : null,
                    ],
                    [
                      t("aio.output_file"),
                      open.output_file_id ? <Mono key="k276">{open.output_file_id}</Mono> : null,
                    ],
                    [
                      t("aio.error_file"),
                      open.error_file_id ? <Mono key="k280">{open.error_file_id}</Mono> : null,
                    ],
                    [t("aio.created"), <Ago key="c" iso={unixIso(open.created_at)} />],
                    [
                      t("aio.completed_at"),
                      open.completed_at ? (
                        <Ago key="k285" iso={unixIso(open.completed_at)} />
                      ) : null,
                    ],
                    [t("aio.expires"), <Ago key="x" iso={unixIso(open.expires_at)} />],
                  ]}
                />
              </SheetBody>
              {BATCH_ACTIVE.has(open.status ?? "") && can(project, "ai:write") && (
                <SheetFooter className="border-t">
                  <Button variant="destructive-outline" onClick={() => setCancel(true)}>
                    {t("aio.cancel_batch")}
                  </Button>
                </SheetFooter>
              )}
            </>
          )}
        </SheetPopup>
      </Sheet>
      <Confirm
        open={cancel}
        onOpenChange={setCancel}
        title={t("aio.cancel_batch")}
        description={t("aio.cancel_batch_body")}
        action={t("aio.cancel_batch")}
        loading={stop.isPending}
        onConfirm={() => open && stop.mutate({ env_id: env.id, batch_id: open.id })}
      />
    </>
  );
}

// --- files -----------------------------------------------------------------------------------------------------

function Files({ upload, setUpload }: { upload: boolean; setUpload: (o: boolean) => void }) {
  const { env, project } = Route.useRouteContext();
  const [purpose] = useUrlFilter("purpose");
  const q = useOpPages<{ files: AiFile[]; next: string | null }>("ai_files.list", {
    env_id: env.id,
    limit: 100,
    ...(purpose ? { purpose } : {}),
  });
  const rows = q.data?.pages.flatMap((p) => p.files ?? []);
  const [remove, setRemove] = useState<AiFile | null>(null);
  const del = useOpMutation("ai_files.delete", {
    onSuccess: () => setRemove(null),
    onError: (e) => toast.error(e),
  });
  const canWrite = can(project, "ai:write");
  const columns: Column<AiFile>[] = [
    {
      id: "name",
      header: t("aio.filename"),
      cell: (f) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{f.filename ?? f.id}</span>
          <Mono className="font-normal text-meta text-muted-foreground">{f.id}</Mono>
        </span>
      ),
      title: (f) => f.filename,
    },
    { id: "purpose", header: t("aio.purpose"), cell: (f) => f.purpose ?? "—", className: "w-28" },
    { id: "size", header: t("aio.size"), numeric: true, cell: (f) => fmtBytes(f.bytes) },
    {
      id: "status",
      header: t("aio.status"),
      cell: (f) => <StatusBadge status={f.status} title={f.status_details ?? undefined} />,
      className: "w-28",
    },
    {
      id: "created",
      header: t("aio.created"),
      cell: (f) => <Ago iso={unixIso(f.created_at)} className="text-muted-foreground" />,
      className: "w-32",
    },
    {
      id: "expires",
      header: t("aio.expires"),
      cell: (f) =>
        f.expires_at ? (
          <Ago iso={unixIso(f.expires_at)} className="text-muted-foreground" />
        ) : (
          t("aio.never")
        ),
      className: "w-32",
    },
    ...(canWrite
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("aio.actions")}</span>,
            label: t("aio.actions"),
            hideable: false,
            cell: (f: AiFile) => (
              <Button size="xs" variant="ghost" onClick={() => setRemove(f)}>
                {t("aio.delete")}
              </Button>
            ),
            className: "w-20",
          },
        ]
      : []),
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-files"
          label={t("aio.files")}
          columns={columns}
          rows={rows}
          rowKey={(f) => f.id}
          loading={q.isPending}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "purpose",
                  label: t("aio.purpose"),
                  options: PURPOSES.map((p) => ({ value: p, label: p })),
                },
              ]}
            />
          }
          empty={
            <EmptyState
              firstRun
              title={t("aio.files_empty")}
              description={t("aio.files_empty_body")}
              action={
                canWrite ? (
                  <Button size="sm" variant="outline" onClick={() => setUpload(true)}>
                    {t("aio.upload_file")}
                  </Button>
                ) : undefined
              }
            />
          }
          footer={<LoadMore q={q} />}
        />
      )}
      {upload && <UploadFile onClose={() => setUpload(false)} />}
      <Confirm
        open={!!remove}
        onOpenChange={(o) => !o && setRemove(null)}
        title={t("aio.delete_file", { name: remove?.filename ?? "" })}
        description={t("aio.delete_file_body")}
        action={t("aio.delete")}
        loading={del.isPending}
        onConfirm={() => remove && del.mutate({ env_id: env.id, file_id: remove.id })}
      />
    </>
  );
}

/** ai_files.create caps `content` at 8 MiB characters; 6 MiB of bytes fits that even as base64. */
export const MAX_UPLOAD_BYTES = 6 * 1024 * 1024;

/** The file's content for ai_files.create: valid UTF-8 text as utf8, anything else base64. */
export async function encodeFile(
  f: Blob,
): Promise<{ content: string; encoding: "utf8" | "base64" }> {
  const bytes = new Uint8Array(await f.arrayBuffer());
  try {
    const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    if (!text.includes("\u0000")) return { content: text, encoding: "utf8" };
  } catch {
    // not UTF-8: base64 keeps the bytes unchanged
  }
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000)
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return { content: btoa(bin), encoding: "base64" };
}

function UploadFile({ onClose }: { onClose: () => void }) {
  const { env } = Route.useRouteContext();
  const [file, setFile] = useState<File | null>(null);
  const [purpose, setPurpose] = useState("batch");
  const [busy, setBusy] = useState(false);
  const create = useOpMutation("ai_files.create", {
    onSuccess: () => {
      toast.success(t("aio.file_uploaded"));
      onClose();
    },
    onError: (e) => toast.error(e),
    onSettled: () => setBusy(false),
  });
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{t("aio.upload_file")}</DialogTitle>
          <DialogDescription>{t("aio.upload_file_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <Field>
            <FieldLabel>{t("aio.file")}</FieldLabel>
            <Input type="file" onChange={(e) => setFile(e.target.files?.[0] ?? null)} />
            {file && (
              <FieldDescription>
                {fmtBytes(file.size)}
                {file.size > MAX_UPLOAD_BYTES &&
                  ` · ${t("aio.file_too_large", { max: fmtBytes(MAX_UPLOAD_BYTES) })}`}
              </FieldDescription>
            )}
          </Field>
          <Field>
            <FieldLabel>{t("aio.purpose")}</FieldLabel>
            <Choice
              label={t("aio.purpose")}
              value={purpose}
              className="w-full"
              options={PURPOSES.map((p) => ({ value: p, label: p }))}
              onChange={setPurpose}
            />
          </Field>
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={!file || file.size > MAX_UPLOAD_BYTES}
            loading={busy}
            onClick={() => {
              if (!file) return;
              setBusy(true);
              encodeFile(file).then(
                (c) => create.mutate({ env_id: env.id, filename: file.name, purpose, ...c }),
                (e: unknown) => {
                  setBusy(false);
                  toast.error(e, t("aio.file_read_failed"));
                },
              );
            }}
          >
            {t("aio.upload")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

// --- videos ----------------------------------------------------------------------------------------------------

function Videos() {
  const { env, project } = Route.useRouteContext();
  const [status] = useUrlFilter("status");
  const q = useOpPages<{ jobs: VideoJob[]; next: string | null }>(
    "ai_jobs.list",
    { env_id: env.id, limit: 50, ...(status ? { status } : {}) },
    { refetchInterval: 10_000 },
  );
  const rows = q.data?.pages.flatMap((p) => p.jobs ?? []);
  const [picked, setOpen] = useState<VideoJob | null>(null);
  const open = picked && (rows?.find((r) => r.id === picked.id) ?? picked);
  const [cancel, setCancel] = useState(false);
  const [dropOutputs, setDropOutputs] = useState(false);
  const stop = useOpMutation<VideoJob>("ai_jobs.cancel", {
    onSuccess: (j) => {
      setCancel(false);
      setOpen(j);
      toast.success(t("aio.job_cancelled"));
    },
    onError: (e) => toast.error(e),
  });
  const columns: Column<VideoJob>[] = [
    {
      id: "model",
      header: t("aio.model"),
      cell: (j) => (
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="max-w-full shrink-0 truncate">{j.model ?? j.upstream_model ?? "—"}</span>
          <Mono className="font-normal text-meta text-muted-foreground">{j.id}</Mono>
        </span>
      ),
    },
    {
      id: "status",
      header: t("aio.status"),
      cell: (j) => <StatusBadge status={j.status} />,
      className: "w-32",
    },
    {
      id: "progress",
      header: t("aio.progress"),
      cell: (j) =>
        j.progress != null ? (
          <Meter value={j.progress} total={100} label={t("aio.progress")} className="w-36" />
        ) : (
          "—"
        ),
      className: "w-44",
    },
    {
      id: "cost",
      header: t("aio.cost"),
      numeric: true,
      unit: "USD",
      cell: (j) =>
        j.cost_micros != null ? (
          <Cost micros={j.cost_micros} />
        ) : (
          <span className="text-muted-foreground">
            ≈ <Cost micros={j.est_cost_micros} />
          </span>
        ),
    },
    {
      id: "key",
      header: t("aio.key"),
      cell: (j) => <Mono>{j.key_id ?? "—"}</Mono>,
      defaultHidden: true,
    },
    {
      id: "created",
      header: t("aio.created"),
      cell: (j) => <Ago iso={j.inserted_at} className="text-muted-foreground" />,
      className: "w-32",
    },
  ];
  return (
    <>
      {q.isError && !rows ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ai-video-jobs"
          label={t("aio.videos")}
          columns={columns}
          rows={rows}
          rowKey={(j) => j.id}
          loading={q.isPending}
          onOpen={setOpen}
          toolbar={<FilterBar filters={statusFilter(JOB_STATUSES)} />}
          empty={
            status ? (
              <EmptyState variant="no-results" title={t("aio.none_with_status")} />
            ) : (
              <EmptyState title={t("aio.videos_empty")} description={t("aio.videos_empty_body")} />
            )
          }
          footer={<LoadMore q={q} />}
        />
      )}
      <Sheet open={!!open} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup side="right" className="[--sheet-w:32rem]">
          {open && (
            <>
              <SheetHeader>
                <SheetTitle className="flex items-center gap-2">
                  <span className="truncate">{open.model ?? open.upstream_model}</span>
                  <StatusBadge status={open.status} />
                </SheetTitle>
                <SheetDescription>
                  <Mono>{open.id}</Mono>
                </SheetDescription>
              </SheetHeader>
              <SheetBody className="flex flex-col gap-4">
                {open.error && Object.keys(open.error).length > 0 && (
                  <Alert variant="error">
                    <AlertTitle>{open.error.code ?? t("aio.error")}</AlertTitle>
                    <AlertDescription>{open.error.message}</AlertDescription>
                  </Alert>
                )}
                {open.progress != null && (
                  <Meter value={open.progress} total={100} label={t("aio.progress")} />
                )}
                <Facts
                  items={[
                    [
                      t("aio.cost"),
                      open.cost_micros != null ? (
                        <Cost key="k639" micros={open.cost_micros} />
                      ) : null,
                    ],
                    [t("aio.reserved"), <Cost key="r" micros={open.est_cost_micros} />],
                    [
                      t("aio.upstream_model"),
                      open.upstream_model ? <Mono key="k644">{open.upstream_model}</Mono> : null,
                    ],
                    [
                      t("aio.key"),
                      open.key_id ? (
                        <Mono key="k648">{`${open.key_kind ?? ""} ${open.key_id}`}</Mono>
                      ) : null,
                    ],
                    [t("aio.created"), <Ago key="c" iso={open.inserted_at} />],
                    [
                      t("aio.completed_at"),
                      open.completed_at ? <Ago key="k653" iso={open.completed_at} /> : null,
                    ],
                    [t("aio.expires"), <Ago key="x" iso={open.expires_at} />],
                  ]}
                />
                {open.params && Object.keys(open.params).length > 0 && (
                  <section className="flex flex-col gap-1">
                    <h3 className="text-meta text-muted-foreground">{t("aio.params")}</h3>
                    <pre className="overflow-auto rounded-xl border bg-muted/50 p-3 font-mono text-mono">
                      {JSON.stringify(open.params, null, 2)}
                    </pre>
                  </section>
                )}
                {(open.outputs ?? []).length > 0 && (
                  <section className="flex flex-col gap-1">
                    <h3 className="text-meta text-muted-foreground">{t("aio.outputs")}</h3>
                    <ul className="flex flex-col divide-y rounded-xl border">
                      {(open.outputs ?? []).map((o) => (
                        <li key={o.index} className="flex items-center gap-3 px-3 py-2">
                          <span className="flex-1 tabular-nums">#{(o.index ?? 0) + 1}</span>
                          <span className="text-meta text-muted-foreground">{o.mime ?? "—"}</span>
                          <span className="text-meta tabular-nums">{fmtBytes(o.bytes)}</span>
                          <StatusBadge
                            tone={o.stored ? "success" : "neutral"}
                            label={
                              o.stored ? t("aio.stored") : (o.not_stored ?? t("aio.not_stored"))
                            }
                          />
                        </li>
                      ))}
                    </ul>
                  </section>
                )}
              </SheetBody>
              {JOB_ACTIVE.has(open.status ?? "") && can(project, "ai:write") && (
                <SheetFooter className="flex items-center justify-between gap-3 border-t">
                  <Label className="flex font-normal items-center gap-2 text-meta">
                    <Checkbox checked={dropOutputs} onCheckedChange={(v) => setDropOutputs(!!v)} />
                    {t("aio.delete_outputs")}
                  </Label>
                  <Button variant="destructive-outline" onClick={() => setCancel(true)}>
                    {t("aio.cancel_job")}
                  </Button>
                </SheetFooter>
              )}
            </>
          )}
        </SheetPopup>
      </Sheet>
      <Confirm
        open={cancel}
        onOpenChange={setCancel}
        title={t("aio.cancel_job")}
        description={t("aio.cancel_job_body")}
        action={t("aio.cancel_job")}
        loading={stop.isPending}
        onConfirm={() =>
          open &&
          stop.mutate({
            env_id: env.id,
            id: open.id,
            ...(dropOutputs ? { delete_outputs: true } : {}),
          })
        }
      />
    </>
  );
}
