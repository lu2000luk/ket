// Debug artifacts (08 §2.5 `/debug-artifacts`, project-level; 06 §2.5.4): upload from the browser
// (`artifacts.create_upload` → PUT to the presigned link → `artifacts.finalize`), every upload's processing status
// (`artifacts.list_uploads`, polled while one is in flight), the processed artifacts (`artifacts.list`, filters,
// delete) and, for instance readers, the symbolizer sidecar per jobs node (`crashes.symbolizer_status`).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { FileUp, RefreshCw, Trash2 } from "lucide-react";
import { type FormEvent, useRef, useState } from "react";
import { Choice, Confirm, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge, type BadgeProps } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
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
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/debug-artifacts")({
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
  const [uploadFilter, setUploadFilter] = useState<string | undefined>();
  if (!can(project, "artifacts:read")) return <NoAccess />;
  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("artifacts.title")} description={t("artifacts.subtitle")} />
      {can(project, "artifacts:write") && <UploadForm />}
      <Uploads onShowArtifacts={setUploadFilter} />
      <Artifacts uploadId={uploadFilter} onClearUpload={() => setUploadFilter(undefined)} />
      {can(org, "instance:read") && <Symbolizer orgId={org.id} />}
    </div>
  );
}

type Created = { upload: Upload; upload_url: string; upload_method: "PUT"; expires_at: string };
type Step = "idle" | "creating" | "uploading" | "finalizing";

function UploadForm() {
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
    } catch (err) {
      toast.error(err);
    } finally {
      setStep("idle");
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("artifacts.upload")}</h2>
        </CardTitle>
        <CardDescription>{t("artifacts.upload_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        <form className="flex flex-wrap items-end gap-3" onSubmit={submit}>
          <Field>
            <FieldLabel>{t("artifacts.type")}</FieldLabel>
            <Choice
              label={t("artifacts.type")}
              value={type}
              options={ARTIFACT_TYPES.map((a) => ({
                value: a,
                label: t(`artifacts.type_${a}` as MessageKey),
              }))}
              onChange={setType}
            />
          </Field>
          <Field className="w-64">
            <FieldLabel>{t("artifacts.file")}</FieldLabel>
            <Input
              ref={fileRef}
              type="file"
              required
              onChange={(e) => setFile(e.target.files?.[0] ?? null)}
            />
            {file && <FieldDescription>{formatBytes(file.size)}</FieldDescription>}
          </Field>
          <Field className="w-44">
            <FieldLabel>{t("crashes.release")}</FieldLabel>
            <Input
              value={release}
              maxLength={200}
              placeholder={t("crashes.release_placeholder")}
              onChange={(e) => setRelease(e.target.value)}
            />
          </Field>
          <Field className="w-28">
            <FieldLabel>{t("crashes.dist")}</FieldLabel>
            <Input value={dist} maxLength={64} onChange={(e) => setDist(e.target.value)} />
          </Field>
          <Button type="submit" loading={step !== "idle"} disabled={!file}>
            <FileUp aria-hidden />
            {step === "idle" ? t("artifacts.upload_go") : t(`artifacts.step_${step}` as MessageKey)}
          </Button>
        </form>
      </CardPanel>
    </Card>
  );
}

function Uploads({ onShowArtifacts }: { onShowArtifacts: (uploadId: string) => void }) {
  const api = useApi();
  const { project } = Route.useRouteContext();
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
  const rows = q.data?.pages.flatMap((p) => p.uploads) ?? [];
  return (
    <section className="flex flex-col gap-3" aria-label={t("artifacts.uploads")}>
      <div className="flex flex-wrap items-center gap-3">
        <h2 className="font-medium text-lg">{t("artifacts.uploads")}</h2>
        <Choice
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
        <Button variant="ghost" size="sm" loading={q.isFetching} onClick={() => void q.refetch()}>
          <RefreshCw aria-hidden />
          {t("crash_settings.refresh")}
        </Button>
      </div>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-32 w-full" />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("artifacts.no_uploads")}</p>
      ) : (
        <Table aria-label={t("artifacts.uploads")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("crashes.name")}</TableHead>
              <TableHead>{t("artifacts.type")}</TableHead>
              <TableHead>{t("crashes.release")}</TableHead>
              <TableHead>{t("artifacts.status")}</TableHead>
              <TableHead className="text-end">{t("crashes.size")}</TableHead>
              <TableHead className="text-end">{t("artifacts.artifacts")}</TableHead>
              <TableHead>{t("artifacts.uploaded")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((u) => (
              <TableRow key={u.id}>
                <TableCell className="max-w-xs truncate font-mono text-xs" title={u.name ?? u.id}>
                  {u.name || u.id}
                </TableCell>
                <TableCell>{u.type}</TableCell>
                <TableCell className="font-mono text-xs">
                  {[u.release, u.dist].filter(Boolean).join(" · ") || "—"}
                </TableCell>
                <TableCell className="max-w-sm">
                  <Badge variant={uploadVariant(u.status)}>
                    {t(`artifacts.status_${u.status}` as MessageKey)}
                  </Badge>
                  {u.error && (
                    <span className="mt-1 block break-words text-destructive-foreground text-xs">
                      {u.error}
                    </span>
                  )}
                </TableCell>
                <TableCell className="text-end tabular-nums">{formatSize(u.size_bytes)}</TableCell>
                <TableCell className="text-end tabular-nums">
                  {u.artifact_count > 0 ? (
                    <Button
                      variant="link"
                      size="sm"
                      onClick={() => onShowArtifacts(u.id)}
                      aria-label={t("artifacts.show_of", { name: u.name || u.id })}
                    >
                      {formatNumber(u.artifact_count)}
                    </Button>
                  ) : (
                    "0"
                  )}
                </TableCell>
                <TableCell className="whitespace-nowrap">
                  <time dateTime={u.inserted_at} title={u.inserted_at}>
                    {formatAgo(u.inserted_at)}
                  </time>
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("crashes.load_more")}
          </Button>
        </div>
      )}
    </section>
  );
}

const KINDS = ["sourcemap", "proguard", "dsym", "macho", "elf", "pe", "pdb", "breakpad", "wasm"];

function Artifacts({ uploadId, onClearUpload }: { uploadId?: string; onClearUpload: () => void }) {
  const api = useApi();
  const { project } = Route.useRouteContext();
  const [kind, setKind] = useState(ANY);
  const [release, setRelease] = useState("");
  const [debugId, setDebugId] = useState("");
  const [applied, setApplied] = useState<{ release?: string; debug_id?: string }>({});
  const [deleting, setDeleting] = useState<Artifact | null>(null);
  const input = {
    project_id: project.id,
    limit: 50,
    ...(kind === ANY ? {} : { kind }),
    ...applied,
    ...(uploadId ? { upload_id: uploadId } : {}),
  };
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
  const rows = q.data?.pages.flatMap((p) => p.artifacts) ?? [];

  function apply(e: FormEvent) {
    e.preventDefault();
    setApplied({
      ...(release.trim() ? { release: release.trim() } : {}),
      ...(debugId.trim() ? { debug_id: debugId.trim() } : {}),
    });
  }

  return (
    <section className="flex flex-col gap-3" aria-label={t("artifacts.artifacts")}>
      <h2 className="font-medium text-lg">{t("artifacts.artifacts")}</h2>
      <form className="flex flex-wrap items-end gap-3" onSubmit={apply}>
        <Field>
          <FieldLabel>{t("artifacts.kind")}</FieldLabel>
          <Choice
            label={t("artifacts.kind")}
            value={kind}
            options={[
              { value: ANY, label: t("artifacts.any_kind") },
              ...KINDS.map((k) => ({ value: k, label: k })),
            ]}
            onChange={setKind}
          />
        </Field>
        <Field className="w-44">
          <FieldLabel>{t("crashes.release")}</FieldLabel>
          <Input value={release} maxLength={200} onChange={(e) => setRelease(e.target.value)} />
        </Field>
        <Field className="w-80">
          <FieldLabel>{t("artifacts.debug_id")}</FieldLabel>
          <Input
            className="font-mono"
            value={debugId}
            maxLength={64}
            onChange={(e) => setDebugId(e.target.value)}
          />
        </Field>
        <Button type="submit" variant="outline">
          {t("crashes.apply")}
        </Button>
        {uploadId && (
          <Badge variant="outline" className="h-8 gap-2">
            {t("artifacts.of_upload", { id: uploadId })}
            <button type="button" className="underline" onClick={onClearUpload}>
              {t("crashes.reset")}
            </button>
          </Badge>
        )}
      </form>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-32 w-full" />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("artifacts.none")}</p>
      ) : (
        <Table aria-label={t("artifacts.artifacts")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("artifacts.kind")}</TableHead>
              <TableHead>{t("artifacts.identity")}</TableHead>
              <TableHead>{t("crashes.release")}</TableHead>
              <TableHead>{t("artifacts.features")}</TableHead>
              <TableHead className="text-end">{t("crashes.size")}</TableHead>
              <TableHead>{t("artifacts.last_used")}</TableHead>
              {writable && (
                <TableHead>
                  <span className="sr-only">{t("artifacts.delete")}</span>
                </TableHead>
              )}
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((a) => (
              <TableRow key={a.id}>
                <TableCell>
                  <Badge variant="outline">{a.kind}</Badge>
                  {a.arch && <span className="ms-2 text-muted-foreground text-xs">{a.arch}</span>}
                </TableCell>
                <TableCell className="max-w-md">
                  <span
                    className="block truncate font-mono text-xs"
                    title={a.path ?? a.code_file ?? ""}
                  >
                    {a.path || a.code_file || "—"}
                  </span>
                  {a.debug_id && (
                    <span className="block break-all font-mono text-muted-foreground text-xs">
                      {a.debug_id}
                    </span>
                  )}
                </TableCell>
                <TableCell className="font-mono text-xs">
                  {[a.release, a.dist].filter(Boolean).join(" · ") || "—"}
                </TableCell>
                <TableCell>
                  <span className="flex flex-wrap gap-1">
                    {a.features.map((f) => (
                      <Badge key={f} variant="secondary" size="sm">
                        {f}
                      </Badge>
                    ))}
                  </span>
                </TableCell>
                <TableCell className="text-end tabular-nums">{formatBytes(a.size_bytes)}</TableCell>
                <TableCell className="whitespace-nowrap">
                  {a.last_used_at ? formatAgo(a.last_used_at) : t("artifacts.never")}
                </TableCell>
                {writable && (
                  <TableCell>
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t("artifacts.delete_named", {
                        name: a.path || a.debug_id || a.id,
                      })}
                      onClick={() => setDeleting(a)}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  </TableCell>
                )}
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("crashes.load_more")}
          </Button>
        </div>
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
    </section>
  );
}

function Symbolizer({ orgId }: { orgId: string }) {
  const q = useOpQuery<{ nodes: SymbolizerNode[] }>(
    "crashes.symbolizer_status",
    { org_id: orgId },
    { staleTime: 0 },
  );
  return (
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("artifacts.symbolizer")}</h2>
        </CardTitle>
        <CardDescription>{t("artifacts.symbolizer_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        {q.isPending ? (
          <Skeleton className="h-16 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : q.data.nodes.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("artifacts.symbolizer_none")}</p>
        ) : (
          <Table aria-label={t("artifacts.symbolizer")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("crash_settings.spool_node")}</TableHead>
                <TableHead>{t("artifacts.status")}</TableHead>
                <TableHead>{t("artifacts.version")}</TableHead>
                <TableHead className="text-end">{t("artifacts.restarts")}</TableHead>
                <TableHead className="text-end">{t("artifacts.threads")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {q.data.nodes.map((n) => (
                <TableRow key={n.node}>
                  <TableCell className="font-mono text-xs">{n.node}</TableCell>
                  <TableCell>
                    <Badge variant={n.ready ? "success" : n.running ? "warning" : "error"}>
                      {t(
                        n.ready
                          ? "artifacts.ready"
                          : n.running
                            ? "artifacts.starting"
                            : "artifacts.down",
                      )}
                    </Badge>
                    {n.error && (
                      <span className="mt-1 block break-all text-destructive-foreground text-xs">
                        {n.error}
                      </span>
                    )}
                  </TableCell>
                  <TableCell className="font-mono text-xs">{n.version ?? "—"}</TableCell>
                  <TableCell className="text-end tabular-nums">{n.restarts ?? 0}</TableCell>
                  <TableCell className="text-end tabular-nums">{n.threads ?? "—"}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </CardPanel>
    </Card>
  );
}
