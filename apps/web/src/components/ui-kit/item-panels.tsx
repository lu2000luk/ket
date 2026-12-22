// The item editor's other views (19 §13.3, §13.5): History (each commit's preview before and after, the code diff,
// restore into the editor), Variants side by side, "Preview on my site" links and Get code.
import { Download, Link2, Plus, RotateCcw } from "lucide-react";
import { type FormEvent, useMemo, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { DiffFiles } from "@/components/git/history";
import { Ago, AuthorAvatar, subject } from "@/components/git/shared";
import { Panel } from "@/components/page";
import { useScope } from "@/components/scripts/parts";
import { ConfirmButton } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { CopyValue } from "@/components/ui/copy-value";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { shortSha } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import {
  changes,
  deepMerge,
  type Files,
  type Kind,
  type Look,
  manifestOf,
  type UiPreviewLink,
  variantFiles,
  variantProps,
  variantsOf,
} from "@/lib/ui-kit";
import { cn } from "@/lib/utils";
import { previewProps, Segmented, Thumb, textFiles, useCompile } from "./parts";
import { DEVICES, PreviewFrame } from "./preview-frame";

type Commit = {
  sha?: string;
  message?: string;
  parents?: string[];
  author?: { name?: string; time?: string };
};
type FilesOut = { files?: { path?: string; encoding?: string; content?: string | null }[] };

/** The text files of an item at a revision. */
function useFilesAt(path: string, ref: string | undefined) {
  const { project } = useScope();
  const q = useOpQuery<FilesOut>(
    "ui_kit.files",
    { project_id: project.id, item: path, ref: ref ?? "" },
    { enabled: !!ref, retry: false },
  );
  return useMemo(() => (q.data ? textFiles(q.data.files).text : undefined), [q.data]);
}

// --- history ------------------------------------------------------------------------------------------------

export function HistoryPanel({
  path,
  kind,
  branch,
  scheme,
  onRestore,
}: {
  path: string;
  kind: Kind;
  branch: string;
  scheme: "light" | "dark";
  /** loads a revision's files into the editor (unsaved); absent when read-only */
  onRestore?: (files: Files, sha: string) => void;
}) {
  const { project } = useScope();
  const api = useApi();
  const log = useOpQuery<{ commits?: Commit[] }>("ui_kit.history", {
    project_id: project.id,
    item: path,
    ref: branch,
    limit: 50,
  });
  const commits = log.data?.commits ?? [];
  const [picked, setPicked] = useState<string | null>(null);
  const sel = commits.find((c) => c.sha === picked) ?? commits[0];
  const parent = sel?.parents?.[0];
  const diff = useOpQuery<Parameters<typeof DiffFiles>[0]["data"]>(
    "ui_kit.diff",
    {
      project_id: project.id,
      item: path,
      head: sel?.sha ?? "",
      ...(parent ? { base: parent } : {}),
    },
    { enabled: !!sel?.sha },
  );
  const after = useFilesAt(path, sel?.sha);
  const before = useFilesAt(path, parent);
  const [restoring, setRestoring] = useState(false);

  if (log.error)
    return <QueryError error={log.error} retry={() => void log.refetch()} className="" />;
  if (log.isPending) return <Skeleton className="h-96 rounded-xl" />;
  if (!commits.length) return <EmptyState variant="no-results" title={t("uikit.no_history")} />;

  async function restore() {
    if (!sel?.sha || !onRestore) return;
    setRestoring(true);
    try {
      const out = await api.op<FilesOut>("ui_kit.files", {
        project_id: project.id,
        item: path,
        ref: sel.sha,
      });
      onRestore(textFiles(out.files).text, sel.sha);
    } catch (err) {
      toast.error(err);
    } finally {
      setRestoring(false);
    }
  }

  return (
    <div className="grid min-w-0 gap-4 lg:grid-cols-[18rem_minmax(0,1fr)]">
      <Panel className="max-h-[40rem] overflow-auto p-1">
        <ul className="flex flex-col" aria-label={t("uikit.history")}>
          {commits.map((c) => (
            <li key={c.sha}>
              <button
                type="button"
                aria-current={c.sha === sel?.sha || undefined}
                onClick={() => setPicked(c.sha ?? null)}
                className={cn(
                  "flex w-full min-w-0 items-start gap-2 rounded-lg px-2 py-2 text-start hover:bg-muted",
                  c.sha === sel?.sha && "bg-muted",
                )}
              >
                <AuthorAvatar name={c.author?.name} className="mt-0.5" />
                <span className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate text-body">{subject(c)}</span>
                  <span className="flex gap-2 text-meta text-muted-foreground">
                    <span className="font-mono">{shortSha(c.sha ?? "")}</span>
                    <Ago at={c.author?.time} />
                  </span>
                </span>
              </button>
            </li>
          ))}
        </ul>
      </Panel>
      <div className="flex min-w-0 flex-col gap-4">
        <div className="flex flex-wrap items-center gap-2">
          <span className="min-w-0 flex-1 truncate font-medium text-body">
            {sel ? subject(sel) : ""}
          </span>
          {onRestore && (
            <Button size="sm" variant="outline" loading={restoring} onClick={() => void restore()}>
              <RotateCcw aria-hidden />
              {t("uikit.restore")}
            </Button>
          )}
        </div>
        <div className="grid gap-3 sm:grid-cols-2" data-testid="visual-diff">
          {[
            ["uikit.before", parent, before],
            ["uikit.after", sel?.sha, after],
          ].map(([label, ref, files]) => (
            <figure key={label as string} className="flex min-w-0 flex-col gap-1.5">
              <figcaption className="text-meta text-muted-foreground">
                {t(label as "uikit.before")}
                {ref && <span className="ms-2 font-mono">{shortSha(ref as string)}</span>}
              </figcaption>
              {ref ? (
                <Thumb
                  kind={kind}
                  label={t(label as "uikit.before")}
                  input={{ item: path, ref: ref as string }}
                  files={files as Files | undefined}
                  scheme={scheme}
                  className="overflow-hidden rounded-xl border"
                />
              ) : (
                <div className="grid aspect-[16/10] place-items-center rounded-xl border border-dashed text-meta text-muted-foreground">
                  {t("uikit.no_before")}
                </div>
              )}
            </figure>
          ))}
        </div>
        {diff.error ? (
          <QueryError error={diff.error} className="" />
        ) : diff.data ? (
          <DiffFiles data={diff.data} layout="unified" viewAt={sel?.sha ?? ""} />
        ) : (
          <Skeleton className="h-40 rounded-xl" />
        )}
      </div>
    </div>
  );
}

// --- variants -----------------------------------------------------------------------------------------------

export function VariantsPanel({
  path,
  kind,
  commit,
  base,
  files,
  look,
  scheme,
  onAdd,
}: {
  path: string;
  kind: Kind;
  commit: string | undefined;
  base: Files;
  files: Files;
  look?: Look | null;
  scheme: "light" | "dark";
  /** adds a variant directory with a copy of the entry; absent when read-only */
  onAdd?: (key: string) => void;
}) {
  const keys = variantsOf(files);
  const [device, setDevice] = useState("phone");
  const [key, setKey] = useState("");
  const valid = /^[a-z0-9][a-z0-9_-]{0,31}$/.test(key) && !keys.includes(key);
  const add = onAdd && (
    <form
      className="flex items-center gap-2"
      onSubmit={(e: FormEvent) => {
        e.preventDefault();
        if (!valid) return;
        onAdd(key);
        setKey("");
      }}
    >
      <Input
        size="sm"
        className="w-40 font-mono"
        value={key}
        placeholder="minimal"
        aria-label={t("uikit.variant_key")}
        onChange={(e) => setKey(e.target.value.toLowerCase())}
      />
      <Button size="sm" variant="outline" type="submit" disabled={!valid}>
        <Plus aria-hidden />
        {t("uikit.add_variant")}
      </Button>
    </form>
  );
  if (!keys.length)
    return (
      <EmptyState variant="no-results" title={t("uikit.no_variants")} action={add || undefined} />
    );
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="flex flex-wrap items-center gap-2">
        <Segmented
          label={t("uikit.device")}
          value={device}
          options={[
            ["phone", t("uikit.device_phone")],
            ["desktop", t("uikit.device_desktop")],
          ]}
          onChange={setDevice}
        />
        <div className="ms-auto">{add}</div>
      </div>
      <div className="grid min-w-0 gap-3 md:grid-cols-2 xl:grid-cols-3">
        {[null, ...keys].map((k) => (
          <VariantColumn
            key={k ?? ""}
            variant={k}
            path={path}
            kind={kind}
            commit={commit}
            base={base}
            files={files}
            look={look}
            scheme={scheme}
            device={device}
          />
        ))}
      </div>
    </div>
  );
}

function VariantColumn({
  variant,
  path,
  kind,
  commit,
  base,
  files,
  look,
  scheme,
  device,
}: {
  variant: string | null;
  path: string;
  kind: Kind;
  commit: string | undefined;
  base: Files;
  files: Files;
  look?: Look | null;
  scheme: "light" | "dark";
  device: string;
}) {
  const vf = useMemo(() => (variant ? variantFiles(files, variant) : files), [files, variant]);
  const c = useCompile(
    { item: path, ...(commit ? { ref: commit } : {}), files: changes(base, vf) },
    { delay: 500 },
  );
  const props = useMemo(
    () =>
      deepMerge(previewProps(kind, vf), variantProps(files, variant)) as Record<string, unknown>,
    [kind, vf, files, variant],
  );
  const label = variant ?? t("uikit.base_files");
  return (
    <figure className="flex min-w-0 flex-col overflow-hidden rounded-xl border bg-card">
      <figcaption className="flex items-center gap-2 border-b px-3 py-2 text-body">
        <span className="font-mono">{label}</span>
        {c.data?.status === "failed" && (
          <span className="text-meta text-destructive-foreground">{t("uikit.compile_failed")}</span>
        )}
      </figcaption>
      <PreviewFrame
        label={t("uikit.variant_preview", { variant: label })}
        build={c.data?.build}
        kind={kind}
        props={props}
        look={look}
        scheme={scheme}
        strings={undefined}
        device={DEVICES.find((d) => d.id === device) ?? DEVICES[0]}
        motion={manifestOf(vf).motion as never}
        className="h-96 bg-muted/40 p-3"
      />
    </figure>
  );
}

// --- preview on my site -------------------------------------------------------------------------------------

const BASE = "__base";

export function PreviewLinkDialog({
  open,
  onOpenChange,
  item,
  variants,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  item: { id?: string; path?: string };
  variants: string[];
}) {
  const { env } = useScope();
  const [variant, setVariant] = useState(BASE);
  const [ttl, setTtl] = useState("60");
  const [made, setMade] = useState<UiPreviewLink | null>(null);
  const [error, setError] = useState<unknown>(null);
  const create = useOpMutation<UiPreviewLink>("ui_kit.preview_link");
  const revoke = useOpMutation<UiPreviewLink>("ui_kit.revoke_preview_link");
  const links = useOpQuery<{ links?: UiPreviewLink[] }>(
    "ui_kit.preview_links",
    { env_id: env.id, limit: 100 },
    { enabled: open },
  );
  const mine = (links.data?.links ?? []).filter((l) => l.item_id === item.id);

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError(null);
    try {
      setMade(
        await create.mutateAsync({
          env_id: env.id,
          item: item.id ?? item.path ?? "",
          ttl_minutes: Math.max(1, Math.round(Number(ttl) || 60)),
          ...(variant !== BASE ? { variant } : {}),
        }),
      );
    } catch (err) {
      setError(err);
    }
  }

  return (
    <Dialog
      open={open}
      onOpenChange={(o) => {
        if (!o) setMade(null);
        onOpenChange(o);
      }}
    >
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("uikit.preview_on_site")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <div className="grid gap-3 sm:grid-cols-2">
              {variants.length > 0 && (
                <Field>
                  <FieldLabel>{t("uikit.variant")}</FieldLabel>
                  <Select
                    items={[
                      { value: BASE, label: t("uikit.base_files") },
                      ...variants.map((v) => ({ value: v, label: v })),
                    ]}
                    value={variant}
                    onValueChange={(v) => setVariant(String(v))}
                  >
                    <SelectTrigger aria-label={t("uikit.variant")}>
                      <SelectValue />
                    </SelectTrigger>
                    <SelectPopup>
                      <SelectItem value={BASE}>{t("uikit.base_files")}</SelectItem>
                      {variants.map((v) => (
                        <SelectItem key={v} value={v}>
                          {v}
                        </SelectItem>
                      ))}
                    </SelectPopup>
                  </Select>
                </Field>
              )}
              <Field>
                <FieldLabel>{t("uikit.ttl_minutes")}</FieldLabel>
                <Input
                  type="number"
                  min={1}
                  max={10080}
                  value={ttl}
                  onChange={(e) => setTtl(e.target.value)}
                />
              </Field>
            </div>
            {made && (
              <div
                className="flex flex-col gap-2 rounded-lg bg-muted p-3"
                data-testid="preview-link"
              >
                <span className="text-meta text-muted-foreground">{t("uikit.preview_param")}</span>
                <CopyValue value={made.param ?? ""} label={t("uikit.preview_param")} />
                <span className="text-meta text-muted-foreground">{t("uikit.bookmarklet")}</span>
                <CopyValue value={made.bookmarklet ?? ""} label={t("uikit.bookmarklet")}>
                  <span className="line-clamp-2 break-all">{made.bookmarklet}</span>
                </CopyValue>
              </div>
            )}
            {mine.length > 0 && (
              <ul className="flex flex-col gap-1" aria-label={t("uikit.active_links")}>
                {mine.map((l) => (
                  <li
                    key={l.id}
                    className="flex h-8 items-center gap-2 rounded-lg px-2 text-meta hover:bg-muted"
                  >
                    <Link2 aria-hidden className="size-3.5 text-muted-foreground" />
                    <span className="font-mono">{l.variant ?? t("uikit.base_files")}</span>
                    <span className="text-muted-foreground">
                      {t("uikit.expires")} <Ago at={l.expires_at} />
                    </span>
                    <span className="ms-auto">
                      <ConfirmButton
                        size="xs"
                        variant="ghost"
                        label={t("uikit.revoke")}
                        title={t("uikit.revoke_title", {
                          name: l.variant ?? t("uikit.base_files"),
                        })}
                        description={t("uikit.revoke_body")}
                        pending={revoke.isPending && revoke.variables?.id === l.id}
                        onConfirm={() => revoke.mutate({ env_id: env.id, id: l.id ?? "" })}
                      />
                    </span>
                  </li>
                ))}
              </ul>
            )}
            <ErrorFix error={error} className="text-sm" />
          </DialogPanel>
          <DialogFooter>
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.close")}
            </Button>
            <Button type="submit" loading={create.isPending}>
              {t("uikit.make_link")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

// --- get code -----------------------------------------------------------------------------------------------

export function GetCodeDialog({
  open,
  onOpenChange,
  path,
  branch,
  files,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  path: string;
  branch: string;
  files: Files;
}) {
  const names = Object.keys(files).sort();
  const [pick, setPick] = useState(manifestOf(files).entry as string | undefined);
  const file = pick && pick in files ? pick : (names.find((n) => /^index\./.test(n)) ?? names[0]);
  const download = () => {
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([files[file] ?? ""], { type: "text/plain" }));
    a.download = file.split("/").pop() ?? file;
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  };
  const checkout = `git checkout ${branch} -- ${path}`;
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="sm:max-w-3xl">
        <DialogHeader>
          <DialogTitle>{t("uikit.get_code")}</DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-3">
          <CopyValue value={checkout} label={t("uikit.git_command")} />
          <div className="flex flex-wrap items-center gap-2">
            <Select
              items={names.map((n) => ({ value: n, label: n }))}
              value={file}
              onValueChange={(v) => setPick(String(v))}
            >
              <SelectTrigger
                size="sm"
                className="w-auto min-w-48 font-mono"
                aria-label={t("uikit.files")}
              >
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {names.map((n) => (
                  <SelectItem key={n} value={n}>
                    {n}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            <div className="ms-auto flex gap-2">
              <CopyValue value={files[file] ?? ""} label={file}>
                {t("uikit.copy_file")}
              </CopyValue>
              <Button size="sm" variant="outline" onClick={download}>
                <Download aria-hidden />
                {t("uikit.download")}
              </Button>
            </div>
          </div>
          <CodeBlock
            label={file}
            text={files[file] ?? ""}
            className="max-h-[50vh]"
            copyButton={false}
          />
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}
