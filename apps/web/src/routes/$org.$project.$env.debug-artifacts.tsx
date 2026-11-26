// Debug artifacts (08 §2.5 `/debug-artifacts`, project-level; 06 §2.5.4): upload from the browser in a sheet
// (`artifacts.create_upload` → PUT to the presigned link → `artifacts.finalize`), every upload's processing status
// (`artifacts.list_uploads`, polled while one is in flight), the processed artifacts (`artifacts.list`, URL-synced
// filter chips, delete) and, for instance readers, the symbolizer sidecar per jobs node (`crashes.symbolizer_status`).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { FileUp, RefreshCw, Trash2 } from "lucide-react";
import { type FormEvent, useRef, useState } from "react";
import { Choice, Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono } from "@/components/detail";
import { FilterBar, OptionMenu } from "@/components/filter-bar";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, ListSkeleton, NoAccess, QueryError } from "@/components/states";
import { StatusBadge, toneFromVariant } from "@/components/status-badge";
import type { BadgeProps } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  ARTIFACT_TYPES,
  type Artifact,
  formatBytes,
  formatSize,
  type SymbolizerNode,
  UPLOAD_STATUSES,
  type Upload,
} from "@/lib/crashes";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const KINDS = ["sourcemap", "proguard", "dsym", "macho", "elf", "pe", "pdb", "breakpad", "wasm"];

export interface ArtifactSearch {
  kind?: string;
  release?: string;
  debug_id?: string;
  upload_id?: string;
}

const str = (v: unknown, max: number) =>
  typeof v === "string" && v.trim() !== "" && v.length <= max ? v.trim() : undefined;

export function parseArtifactSearch(s: Record<string, unknown>): ArtifactSearch {
  const out: ArtifactSearch = {
    kind: KINDS.find((k) => k === s.kind),
    release: str(s.release, 200),
    debug_id: str(s.debug_id, 64),
    upload_id: str(s.upload_id, 64),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

export const Route = createFileRoute("/$org/$project/$env/debug-artifacts")({
  validateSearch: parseArtifactSearch,
  head: () => ({ meta: [{ title: `${t("artifacts.title")} · Ket` }] }),
  component: ArtifactsPage,
});

const ANY = "any";
const IN_FLIGHT = new Set(["pending", "queued", "processing"]);
// the upload URL lives 1 h (artifacts.ex @url_ttl_s): an older `pending` upload was abandoned, stop polling it
const URL_TTL_MS = 3_600_000;
export const inFlight = (u: { status: string; inserted_at: string }, now = Date.now()) =>
  IN_FLIGHT.has(u.status) &&
  (u.status !== "pending" || now - Date.parse(u.inserted_at) < URL_TTL_MS);

export function uploadVariant(s: string): BadgeProps["variant"] {
  if (s === "done") return "success";
  if (s === "failed") return "error";
  if (s === "processing" || s === "queued") return "info";
  return "secondary";
}

function ArtifactsPage() {
  const { project, org } = Route.useRouteContext();
  const [uploading, setUploading] = useState(false);
  if (!can(project, "artifacts:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("artifacts.title")}
        description={t("artifacts.subtitle")}
        actions={
          can(project, "artifacts:write") && (
            <Button onClick={() => setUploading(true)}>
              <FileUp aria-hidden />
              {t("artifacts.upload")}
            </Button>
          )
        }
      />
      <Uploads />
      <Artifacts />
      {can(org, "instance:read") && <Symbolizer orgId={org.id} />}
      <UploadSheet open={uploading} onOpenChange={setUploading} />
    </Page>
  );
}

type Created = { upload: Upload; upload_url: string; upload_method: "PUT"; expires_at: string };
type Step = "idle" | "creating" | "uploading" | "finalizing";

function UploadSheet({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const [type, setType] = useState<string>("bundle");
  const [release, setRelease] = useState("");
  const [dist, setDist] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [step, setStep] = useState<Step>("idle");
  const fileRef = useRef<HTMLInputElement>(null);
  const finalize = useOpMutation<Upload>("artifacts.finalize");

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!file) return;
    try {
      setStep("creating");
      const created = await api.op<Created>("artifacts.create_upload", {
        project_id: project.id,
        type,
        name: file.name.slice(0, 1024),
        size_bytes: file.size,
        ...(release.trim() ? { release: release.trim() } : {}),
        ...(dist.trim() ? { dist: dist.trim() } : {}),
      });
      setStep("uploading");
      // the presigned link carries its own auth: no session cookie, no CSRF header
      const res = await fetch(created.upload_url, {
        method: created.upload_method,
        body: file,
        credentials: "omit",
      });
      if (!res.ok) throw new Error(t("artifacts.put_failed", { status: res.status }));
      setStep("finalizing");
      await finalize.mutateAsync({ project_id: project.id, upload_id: created.upload.id });
      toast.success(t("artifacts.uploaded", { name: file.name }));
      setFile(null);
      if (fileRef.current) fileRef.current.value = "";
      onOpenChange(false);
    } catch (err) {
      toast.error(err);
    } finally {
      setStep("idle");
    }
  }

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup>
        <form className="flex min-h-0 flex-1 flex-col" onSubmit={submit}>
          <SheetHeader>
            <SheetTitle>{t("artifacts.upload")}</SheetTitle>
            <SheetDescription>{t("artifacts.upload_body")}</SheetDescription>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("artifacts.type")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("artifacts.type")}
                value={type}
                options={ARTIFACT_TYPES.map((a) => ({
                  value: a,
                  label: t(`artifacts.type_${a}` as MessageKey),
                }))}
                onChange={setType}
              />
            </Field>
            <Field>
              <FieldLabel>{t("artifacts.file")}</FieldLabel>
              <Input
                ref={fileRef}
                type="file"
                required
                onChange={(e) => setFile(e.target.files?.[0] ?? null)}
              />
              {file && <FieldDescription>{formatBytes(file.size)}</FieldDescription>}
            </Field>
            <Field>
              <FieldLabel>
                {t("crashes.release")}{" "}
                <span className="text-muted-foreground">{t("detail.optional")}</span>
              </FieldLabel>
              <Input
                value={release}
                maxLength={200}
                className="font-mono"
                placeholder={t("crashes.release_placeholder")}
                onChange={(e) => setRelease(e.target.value)}
              />
            </Field>
            <Field>
              <FieldLabel>
                {t("crashes.dist")}{" "}
                <span className="text-muted-foreground">{t("detail.optional")}</span>
              </FieldLabel>
              <Input
                value={dist}
                maxLength={64}
                className="font-mono"
                onChange={(e) => setDist(e.target.value)}
              />
            </Field>
          </SheetBody>
          <SheetFooter>
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={step !== "idle"} disabled={!file}>
              <FileUp aria-hidden />
              {step === "idle"
                ? t("artifacts.upload_go")
                : t(`artifacts.step_${step}` as MessageKey)}
            </Button>
          </SheetFooter>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

function Uploads() {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const navigate = useNavigate({ from: Route.fullPath });
  const [status, setStatus] = useState(ANY);
  const input = {
    project_id: project.id,
    limit: 50,
    ...(status === ANY ? {} : { status }),
  };
  const q = useInfiniteQuery({
    queryKey: ["artifacts.list_uploads", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ uploads: Upload[]; next: string | null }>(
        "artifacts.list_uploads",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    // poll while an upload is still being processed
    refetchInterval: (query) =>
      query.state.data?.pages.some((p) => p.uploads.some((u) => inFlight(u))) ? 3000 : false,
  });
  const rows = q.data?.pages.flatMap((p) => p.uploads);
  const columns: Column<Upload>[] = [
    {
      id: "name",
      header: t("crashes.name"),
      title: (u) => u.name ?? u.id,
      cell: (u) => (
        <span className="flex min-w-0 flex-col py-1.5">
          <span className="truncate text-mono">{u.name || u.id}</span>
          {u.error && (
            <span className="whitespace-normal break-words font-normal text-destructive-foreground text-meta">
              {u.error}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "status",
      header: t("artifacts.status"),
      cell: (u) => (
        <StatusBadge
          tone={toneFromVariant(uploadVariant(u.status))}
          label={t(`artifacts.status_${u.status}` as MessageKey)}
        />
      ),
    },
    { id: "type", header: t("artifacts.type"), className: "max-lg:hidden", cell: (u) => u.type },
    {
      id: "release",
      header: t("crashes.release"),
      cell: (u) => (
        <span className="text-mono">{[u.release, u.dist].filter(Boolean).join(" · ") || "—"}</span>
      ),
    },
    {
      id: "size",
      header: t("crashes.size"),
      numeric: true,
      className: "max-lg:hidden",
      cell: (u) => formatSize(u.size_bytes),
    },
    {
      id: "count",
      header: t("artifacts.artifacts"),
      numeric: true,
      cell: (u) =>
        u.artifact_count > 0 ? (
          <Button
            variant="link"
            size="sm"
            className="h-auto px-0 tabular-nums"
            onClick={() => void navigate({ search: { upload_id: u.id } })}
            aria-label={t("artifacts.show_of", { name: u.name || u.id })}
          >
            {formatNumber(u.artifact_count)}
          </Button>
        ) : (
          "0"
        ),
    },
    {
      id: "uploaded",
      header: t("artifacts.uploaded_col"),
      className: "whitespace-nowrap",
      cell: (u) => <Ago iso={u.inserted_at} />,
    },
  ];
  return (
    <Section
      title={t("artifacts.uploads")}
      description={t("artifacts.uploads_body")}
      actions={
        <>
          <OptionMenu
            label={t("artifacts.status")}
            value={status}
            options={[
              { value: ANY, label: t("artifacts.any_status") },
              ...UPLOAD_STATUSES.map((s) => ({
                value: s,
                label: t(`artifacts.status_${s}` as MessageKey),
              })),
            ]}
            onChange={setStatus}
          />
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label={t("crash_settings.refresh")}
            title={t("crash_settings.refresh")}
            loading={q.isFetching && !q.isPending}
            onClick={() => void q.refetch()}
          >
            <RefreshCw aria-hidden />
          </Button>
        </>
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="artifact-uploads"
          label={t("artifacts.uploads")}
          columns={columns}
          rows={rows}
          rowKey={(u) => u.id}
          loading={q.isPending}
          controls={false}
          maxHeight="24rem"
          empty={
            <EmptyState
              variant={status === ANY ? "first-run" : "no-results"}
              title={t("artifacts.no_uploads")}
              description={t("artifacts.no_uploads_body")}
            />
          }
          footer={
            q.hasNextPage && (
              <div>
                <Button
                  variant="outline"
                  size="sm"
                  loading={q.isFetchingNextPage}
                  onClick={() => void q.fetchNextPage()}
                >
                  {t("crashes.load_more")}
                </Button>
              </div>
            )
          }
        />
      )}
    </Section>
  );
}

function ArtifactSearchBox({ search }: { search: ArtifactSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [release, setRelease] = useState(search.release ?? "");
  const [debugId, setDebugId] = useState(search.debug_id ?? "");
  function apply(e: FormEvent) {
    e.preventDefault();
    void navigate({
      search: parseArtifactSearch({ ...search, release, debug_id: debugId }),
    });
  }
  return (
    <form className="flex flex-wrap items-center gap-2" onSubmit={apply}>
      <Input
        aria-label={t("crashes.release")}
        size="sm"
        className="w-40 font-mono"
        value={release}
        maxLength={200}
        placeholder={t("crashes.release")}
        onChange={(e) => setRelease(e.target.value)}
      />
      <Input
        aria-label={t("artifacts.debug_id")}
        size="sm"
        className="w-72 font-mono"
        value={debugId}
        maxLength={64}
        placeholder={t("artifacts.debug_id")}
        onChange={(e) => setDebugId(e.target.value)}
      />
      <Button type="submit" size="sm" variant="outline">
        {t("crashes.apply")}
      </Button>
    </form>
  );
}

function Artifacts() {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const [deleting, setDeleting] = useState<Artifact | null>(null);
  const input = { project_id: project.id, limit: 50, ...search };
  const q = useInfiniteQuery({
    queryKey: ["artifacts.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ artifacts: Artifact[]; next: string | null }>(
        "artifacts.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const del = useOpMutation<unknown>("artifacts.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("artifacts.deleted"));
    },
    onError: (e) => toast.error(e),
  });
  const writable = can(project, "artifacts:write");
  const rows = q.data?.pages.flatMap((p) => p.artifacts);
  const free = (key: keyof ArtifactSearch, label: string) =>
    search[key]
      ? [{ key, label, options: [{ value: String(search[key]), label: String(search[key]) }] }]
      : [];
  const columns: Column<Artifact>[] = [
    {
      id: "identity",
      header: t("artifacts.identity"),
      title: (a) => a.path ?? a.code_file ?? a.debug_id ?? undefined,
      cell: (a) => (
        <span className="flex min-w-0 flex-col py-1.5">
          <span className="truncate text-mono">{a.path || a.code_file || "—"}</span>
          {a.debug_id && (
            <span className="truncate font-normal text-mono text-muted-foreground">
              {a.debug_id}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "kind",
      header: t("artifacts.kind"),
      cell: (a) => (
        <span className="flex items-center gap-2">
          {a.kind}
          {a.arch && <span className="text-meta text-muted-foreground">{a.arch}</span>}
        </span>
      ),
    },
    {
      id: "release",
      header: t("crashes.release"),
      cell: (a) => (
        <span className="text-mono">{[a.release, a.dist].filter(Boolean).join(" · ") || "—"}</span>
      ),
    },
    {
      id: "features",
      header: t("artifacts.features"),
      className: "max-lg:hidden",
      cell: (a) => <span className="text-meta text-muted-foreground">{a.features.join(", ")}</span>,
    },
    {
      id: "size",
      header: t("crashes.size"),
      numeric: true,
      cell: (a) => formatBytes(a.size_bytes),
    },
    {
      id: "used",
      header: t("artifacts.last_used"),
      className: "whitespace-nowrap",
      cell: (a) =>
        a.last_used_at ? (
          <Ago iso={a.last_used_at} />
        ) : (
          <span className="text-muted-foreground">{t("artifacts.never")}</span>
        ),
    },
    ...(writable
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("artifacts.delete")}</span>,
            label: t("artifacts.delete"),
            hideable: false,
            className: "w-10",
            cell: (a: Artifact) => (
              <Button
                variant="ghost"
                size="icon-sm"
                aria-label={t("artifacts.delete_named", { name: a.path || a.debug_id || a.id })}
                onClick={() => setDeleting(a)}
              >
                <Trash2 aria-hidden />
              </Button>
            ),
          },
        ]
      : []),
  ];

  return (
    <Section title={t("artifacts.artifacts")} description={t("artifacts.artifacts_body")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="artifacts"
          label={t("artifacts.artifacts")}
          columns={columns}
          rows={rows}
          rowKey={(a) => a.id}
          loading={q.isPending}
          toolbar={
            <FilterBar
              className="flex-1"
              filters={[
                {
                  key: "kind",
                  label: t("artifacts.kind"),
                  options: KINDS.map((k) => ({ value: k, label: k })),
                },
                ...free("upload_id", t("artifacts.upload_filter")),
                ...free("release", t("crashes.release")),
                ...free("debug_id", t("artifacts.debug_id")),
              ]}
            >
              <ArtifactSearchBox key={JSON.stringify(search)} search={search} />
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={Object.keys(search).length ? "no-results" : "first-run"}
              title={t("artifacts.none")}
              description={t("artifacts.none_body")}
            />
          }
          footer={
            q.hasNextPage && (
              <div>
                <Button
                  variant="outline"
                  size="sm"
                  loading={q.isFetchingNextPage}
                  onClick={() => void q.fetchNextPage()}
                >
                  {t("crashes.load_more")}
                </Button>
              </div>
            )
          }
        />
      )}
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("artifacts.delete_title")}
        description={t("artifacts.delete_body")}
        action={t("artifacts.delete")}
        loading={del.isPending}
        onConfirm={() =>
          deleting && del.mutate({ project_id: project.id, artifact_id: deleting.id })
        }
      />
    </Section>
  );
}

function Symbolizer({ orgId }: { orgId: string }) {
  const q = useOpQuery<{ nodes: SymbolizerNode[] }>(
    "crashes.symbolizer_status",
    { org_id: orgId },
    { staleTime: 0 },
  );
  return (
    <Section title={t("artifacts.symbolizer")} description={t("artifacts.symbolizer_body")}>
      {q.isPending ? (
        <ListSkeleton rows={2} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.data.nodes.length === 0 ? (
        <EmptyState variant="no-results" title={t("artifacts.symbolizer_none")} />
      ) : (
        <Panel>
          <ul aria-label={t("artifacts.symbolizer")} className="divide-y">
            {q.data.nodes.map((n) => (
              <li key={n.node} className="flex flex-wrap items-center gap-x-6 gap-y-1 px-4 py-3">
                <span className="min-w-48 flex-1">
                  <Mono>{n.node}</Mono>
                </span>
                <StatusBadge
                  tone={n.ready ? "success" : n.running ? "warning" : "error"}
                  label={t(
                    n.ready
                      ? "artifacts.ready"
                      : n.running
                        ? "artifacts.starting"
                        : "artifacts.down",
                  )}
                />
                <span className="text-meta text-muted-foreground">
                  {t("artifacts.version")}{" "}
                  <span className="text-mono text-foreground">{n.version ?? "—"}</span>
                </span>
                <span className="text-meta text-muted-foreground tabular-nums">
                  {t("artifacts.restarts")}{" "}
                  <span className="text-foreground">{n.restarts ?? 0}</span>
                </span>
                <span className="text-meta text-muted-foreground tabular-nums">
                  {t("artifacts.threads")}{" "}
                  <span className="text-foreground">{n.threads ?? "—"}</span>
                </span>
                {n.error && (
                  <span className="basis-full break-all text-destructive-foreground text-meta">
                    {n.error}
                  </span>
                )}
              </li>
            ))}
          </ul>
        </Panel>
      )}
    </Section>
  );
}
