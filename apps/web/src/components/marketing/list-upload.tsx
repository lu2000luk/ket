// Audience lists (22 §4, #421): the new-list / re-upload dialog with its mapping step (a parsed preview of the file,
// the identifier column and kind, the columns kept as template variables, the phone region and what happens to
// unmatched rows) and the list's detail sheet (import counts, members, unmatched download, refresh, delete).
import { FileUp, Link2, RefreshCw, Trash2 } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { F, label, useScope } from "@/components/marketing/shared";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Facts } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  type AudienceList,
  fileContent,
  ID_KINDS,
  type IdKind,
  INLINE_MAX,
  type ListPreview,
} from "@/lib/broadcasts";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const LIST_TONE = {
  empty: "neutral",
  importing: "info",
  ready: "success",
  failed: "error",
} as const;

/** How a file's rows map to people: what the create and upload Ops take besides the file. */
export interface Mapping {
  id_column: string | null;
  id_kind: IdKind;
  columns: string[];
  default_region: string;
  unmatched_policy: "skip" | "create_profiles";
  attested: boolean;
}

export const mappingOf = (p: ListPreview): Mapping => ({
  id_column: p.suggested_id_column ?? p.columns[0] ?? null,
  id_kind: p.suggested_id_kind,
  columns: [],
  default_region: "",
  unmatched_policy: "skip",
  attested: false,
});

/** The Op fields of a mapping; creating profiles is only offered (and only sent) for email and phone lists. */
export function mappingInput(m: Mapping): Record<string, unknown> {
  const create = m.unmatched_policy === "create_profiles" && ["email", "phone"].includes(m.id_kind);
  return {
    ...(m.id_column ? { id_column: m.id_column } : {}),
    id_kind: m.id_kind,
    columns: m.columns.filter((c) => c !== m.id_column),
    ...(m.id_kind === "phone" && m.default_region
      ? { default_region: m.default_region.toUpperCase() }
      : {}),
    unmatched_policy: create ? "create_profiles" : "skip",
    ...(create ? { consent_basis: "attested" } : {}),
  };
}

/** What blocks the import: profiles need the consent attestation, a region is two letters. */
export function mappingIssue(m: Mapping): string | null {
  if (
    m.unmatched_policy === "create_profiles" &&
    ["email", "phone"].includes(m.id_kind) &&
    !m.attested
  )
    return t("bc.list_attest_needed");
  if (m.id_kind === "phone" && m.default_region && !/^[A-Za-z]{2}$/.test(m.default_region))
    return t("bc.list_region_invalid");
  return null;
}

// a CSV preview needs only the first rows: a big file is cut (the server reads 20 rows)
const PREVIEW_BYTES = 256 * 1024;

async function previewContent(file: File) {
  if (/\.xlsx$/i.test(file.name)) return fileContent(file);
  return { content: await file.slice(0, PREVIEW_BYTES).text(), encoding: "utf8" as const };
}

/** The parsed file and the mapping controls. */
export function ListMapping({
  preview: p,
  value: m,
  onChange,
}: {
  preview: ListPreview;
  value: Mapping;
  onChange: (m: Mapping) => void;
}) {
  const set = (x: Partial<Mapping>) => onChange({ ...m, ...x });
  const idx = m.id_column ? p.columns.indexOf(m.id_column) : -1;
  const extra = p.columns.filter((c) => c !== m.id_column);
  const profiles = m.id_kind === "email" || m.id_kind === "phone";
  return (
    <div className="flex min-w-0 flex-col gap-4">
      <p className="text-meta text-muted-foreground">
        {[
          p.format.toUpperCase(),
          p.encoding,
          p.delimiter && t("bc.list_delimiter", { d: p.delimiter === "\t" ? "tab" : p.delimiter }),
          p.header ? t("bc.list_header") : t("bc.list_no_header"),
        ]
          .filter(Boolean)
          .join(" · ")}
      </p>
      <div className="max-h-56 overflow-auto rounded-xl border">
        <table className="w-full text-body" aria-label={t("bc.list_rows")}>
          <thead className="sticky top-0 bg-card">
            <tr className="border-b">
              {p.columns.map((c, i) => (
                <th
                  // biome-ignore lint/suspicious/noArrayIndexKey: headers may repeat; columns are positional
                  key={`${i}-${c}`}
                  scope="col"
                  className={
                    i === idx
                      ? "whitespace-nowrap bg-brand/10 px-3 py-2 text-start font-medium"
                      : "whitespace-nowrap px-3 py-2 text-start font-medium text-muted-foreground"
                  }
                >
                  {c}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {p.rows.slice(0, 8).map((r, j) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: preview rows are positional
              <tr key={j} className="border-b last:border-0">
                {p.columns.map((c, i) => (
                  <td
                    // biome-ignore lint/suspicious/noArrayIndexKey: headers may repeat; columns are positional
                    key={`${i}-${c}`}
                    className={
                      i === idx
                        ? "max-w-48 truncate bg-brand/5 px-3 py-1.5"
                        : "max-w-48 truncate px-3 py-1.5"
                    }
                  >
                    {r[i] ?? ""}
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div className="grid min-w-0 gap-4 sm:grid-cols-2">
        <F label={t("bc.list_id_column")}>
          <Choice
            label={t("bc.list_id_column")}
            className="w-full"
            value={m.id_column ?? ""}
            onChange={(c) => set({ id_column: c, columns: m.columns.filter((x) => x !== c) })}
            options={p.columns.map((c) => ({ value: c, label: c }))}
          />
        </F>
        <F label={t("bc.list_id_kind")}>
          <Choice
            label={t("bc.list_id_kind")}
            className="w-full"
            value={m.id_kind}
            onChange={(k) => set({ id_kind: k as IdKind })}
            options={ID_KINDS.map((k) => ({ value: k, label: label("idkind", k) }))}
          />
        </F>
        {m.id_kind === "phone" && (
          <F label={t("bc.list_region")} hint={t("bc.list_region_hint")}>
            <Input
              value={m.default_region}
              maxLength={2}
              className="w-24 uppercase"
              onChange={(e) => set({ default_region: e.target.value })}
            />
          </F>
        )}
      </div>
      {extra.length > 0 && (
        <fieldset className="flex min-w-0 flex-col gap-2">
          <legend className="mb-2 font-medium text-body">{t("bc.list_columns")}</legend>
          <div className="flex flex-wrap gap-x-5 gap-y-2">
            {extra.map((c) => (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox is the label's control
              <label key={c} className="flex items-center gap-2 text-body">
                <Checkbox
                  checked={m.columns.includes(c)}
                  onCheckedChange={(on) =>
                    set({ columns: on ? [...m.columns, c] : m.columns.filter((x) => x !== c) })
                  }
                />
                <span className="font-mono text-mono">{`list.${c}`}</span>
              </label>
            ))}
          </div>
        </fieldset>
      )}
      {profiles && (
        <div className="flex min-w-0 flex-col gap-2">
          <F label={t("bc.list_unmatched")}>
            <Choice
              label={t("bc.list_unmatched")}
              className="w-full sm:w-80"
              value={m.unmatched_policy}
              onChange={(v) => set({ unmatched_policy: v as Mapping["unmatched_policy"] })}
              options={(["skip", "create_profiles"] as const).map((v) => ({
                value: v,
                label: label("unmatched", v),
              }))}
            />
          </F>
          {m.unmatched_policy === "create_profiles" && (
            // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox is the label's control
            <label className="flex items-start gap-2 text-body">
              <Checkbox
                className="mt-0.5"
                checked={m.attested}
                onCheckedChange={(on) => set({ attested: !!on })}
              />
              {t("bc.list_attest")}
            </label>
          )}
        </div>
      )}
    </div>
  );
}

type Source = "upload" | "url";

/** A new list (file or URL) or a new file for an upload list (`list`). */
export function ListDialog({
  list,
  onClose,
  onDone,
}: {
  list?: AudienceList;
  onClose: () => void;
  onDone?: (l: AudienceList) => void;
}) {
  const { env } = useScope();
  const [source, setSource] = useState<Source>(list?.source ?? "upload");
  const [name, setName] = useState("");
  const [url, setUrl] = useState("");
  const [refreshH, setRefreshH] = useState("24");
  const [file, setFile] = useState<File | null>(null);
  const [mapping, setMapping] = useState<Mapping | null>(null);
  const [busy, setBusy] = useState(false);
  const preview = useOpMutation<ListPreview>("audience_lists.preview", {
    onSuccess: (p) =>
      setMapping(
        list
          ? {
              ...mappingOf(p),
              id_column:
                list.id_column && p.columns.includes(list.id_column)
                  ? list.id_column
                  : mappingOf(p).id_column,
              id_kind: list.id_kind,
              columns: list.columns.filter((c) => p.columns.includes(c)),
              default_region: list.default_region ?? "",
            }
          : mappingOf(p),
      ),
    onError: (e) => toast.error(e),
  });
  const create = useOpMutation<AudienceList>("audience_lists.create");
  const upload = useOpMutation<{ audience_list: AudienceList; upload: { url: string } | null }>(
    "audience_lists.upload",
  );

  async function pick(f: File | undefined) {
    setFile(f ?? null);
    setMapping(null);
    if (!f) return;
    if (!name && !list) setName(f.name.replace(/\.(csv|xlsx|txt)$/i, ""));
    preview.mutate({ env_id: env.id, ...(await previewContent(f)) });
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (busy) return;
    setBusy(true);
    try {
      if (source === "url") {
        const l = await create.mutateAsync({
          env_id: env.id,
          name,
          source: "url",
          url,
          refresh_s: Math.max(1, Number(refreshH) || 24) * 3600,
          ...(mapping ? mappingInput(mapping) : {}),
        });
        toast.success(t("bc.list_created"));
        onDone?.(l);
      } else if (file && mapping) {
        const l = list ?? (await create.mutateAsync({ env_id: env.id, name, source: "upload" }));
        const inline = file.size <= INLINE_MAX;
        const out = await upload.mutateAsync({
          env_id: env.id,
          id: l.id,
          filename: file.name,
          ...mappingInput(mapping),
          ...(inline ? await fileContent(file) : {}),
        });
        if (!inline && out.upload) {
          const res = await fetch(out.upload.url, {
            method: "PUT",
            body: file,
            credentials: "same-origin",
          });
          if (!res.ok) throw new Error(t("bc.list_upload_failed", { status: res.status }));
        }
        toast.success(t("bc.list_importing"));
        onDone?.(out.audience_list);
      }
      onClose();
    } catch (err) {
      toast.error(err);
    } finally {
      setBusy(false);
    }
  }

  const issue = mapping ? mappingIssue(mapping) : null;
  const ready =
    source === "url"
      ? !!name && /^https:\/\//.test(url) && !issue
      : !!file && !!mapping && (!!list || !!name) && !issue;

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <form onSubmit={submit} className="contents">
          <DialogHeader>
            <DialogTitle>
              {list ? t("bc.list_reupload_title", { name: list.name }) : t("bc.new_list")}
            </DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-5">
            {!list && (
              <>
                <F label={t("mk.name")}>
                  <Input
                    value={name}
                    required
                    maxLength={200}
                    onChange={(e) => setName(e.target.value)}
                  />
                </F>
                <Tabs value={source} onValueChange={(s) => setSource(s as Source)}>
                  <TabsList variant="segmented" aria-label={t("bc.list_source")}>
                    <TabsTab value="upload">
                      <FileUp aria-hidden />
                      {t("bc.list_source_upload")}
                    </TabsTab>
                    <TabsTab value="url">
                      <Link2 aria-hidden />
                      {t("bc.list_source_url")}
                    </TabsTab>
                  </TabsList>
                </Tabs>
              </>
            )}
            {source === "upload" ? (
              <F label={t("bc.list_file")} hint={t("bc.list_file_hint")}>
                <Input
                  type="file"
                  accept=".csv,.xlsx,.txt,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
                  onChange={(e) => void pick(e.target.files?.[0])}
                />
              </F>
            ) : (
              <div className="grid min-w-0 gap-4 sm:grid-cols-[minmax(0,1fr)_8rem]">
                <F label={t("bc.list_url")} hint={t("bc.list_url_hint")}>
                  <Input
                    type="url"
                    value={url}
                    placeholder="https://"
                    onChange={(e) => setUrl(e.target.value)}
                    onBlur={() => setMapping(null)}
                  />
                </F>
                <F label={t("bc.list_refresh")}>
                  <Input
                    type="number"
                    min={1}
                    value={refreshH}
                    onChange={(e) => setRefreshH(e.target.value)}
                    aria-describedby={undefined}
                  />
                </F>
              </div>
            )}
            {source === "url" && (
              <OptionalFields>
                <OptionalField label={t("bc.list_id_kind")}>
                  <Choice
                    label={t("bc.list_id_kind")}
                    value={mapping?.id_kind ?? "email"}
                    onChange={(k) =>
                      setMapping({
                        ...(mapping ?? {
                          id_column: null,
                          columns: [],
                          default_region: "",
                          unmatched_policy: "skip",
                          attested: false,
                        }),
                        id_kind: k as IdKind,
                      })
                    }
                    options={ID_KINDS.map((k) => ({ value: k, label: label("idkind", k) }))}
                  />
                </OptionalField>
              </OptionalFields>
            )}
            {preview.isPending && (
              <p className="text-meta text-muted-foreground">{t("bc.list_reading")}</p>
            )}
            {source === "upload" && preview.data && mapping && (
              <ListMapping preview={preview.data} value={mapping} onChange={setMapping} />
            )}
            {issue && (
              <p role="alert" className="text-body text-destructive-foreground">
                {issue}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" type="button" />}>
              {t("common.cancel")}
            </DialogClose>
            <Button type="submit" disabled={!ready} loading={busy}>
              {source === "url" ? t("bc.list_create") : t("bc.list_import")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

interface Member {
  user_id: string;
  id_hash: string;
  attrs: Record<string, string>;
}

/** A list's detail: status and the latest import, members, the unmatched file, refresh, re-upload and delete. */
export function ListSheet({ list: l, onClose }: { list: AudienceList; onClose: () => void }) {
  const { project, env } = useScope();
  const write = can(project, "messaging:write");
  const [reupload, setReupload] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const live = useOpQuery<AudienceList>(
    "audience_lists.get",
    { env_id: env.id, id: l.id },
    {
      initialData: l,
      refetchInterval: (q) => (q.state.data?.status === "importing" ? 3000 : false),
    },
  );
  const x = live.data ?? l;
  const refresh = useSave("audience_lists.refresh", undefined, t("bc.list_refreshing"));
  const del = useSave("audience_lists.delete", onClose, t("bc.list_deleted"));
  const unmatched = useSave<{ url: string }>(
    "audience_lists.unmatched",
    (r) => {
      const a = document.createElement("a");
      a.href = r.url;
      a.click();
    },
    null,
  );
  const members = useOpPages<{ members: Member[]; next: string | null }>("audience_lists.members", {
    env_id: env.id,
    id: l.id,
    limit: 100,
  });
  const i = x.import;
  const cols: Column<Member>[] = [
    {
      id: "user",
      header: t("bc.user"),
      cell: (m) => <span className="truncate font-mono text-mono">{m.user_id}</span>,
    },
    ...x.columns.map((c) => ({
      id: `attr-${c}`,
      header: c,
      cell: (m: Member) => <span className="truncate">{m.attrs[c] ?? ""}</span>,
    })),
  ];
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader>
          <SheetTitle className="flex min-w-0 items-center gap-2">
            <span className="truncate">{x.name}</span>
            <StatusBadge tone={LIST_TONE[x.status]} label={label("liststatus", x.status)} />
          </SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          {write && (
            <div className="flex flex-wrap gap-2">
              {x.source === "upload" ? (
                <Button variant="outline" onClick={() => setReupload(true)}>
                  <FileUp aria-hidden />
                  {t("bc.list_reupload")}
                </Button>
              ) : (
                <Button
                  variant="outline"
                  loading={refresh.isPending}
                  disabled={x.status === "importing"}
                  onClick={() => refresh.mutate({ env_id: env.id, id: x.id })}
                >
                  <RefreshCw aria-hidden />
                  {t("bc.list_refresh_now")}
                </Button>
              )}
              {(i?.unmatched ?? 0) + (i?.invalid ?? 0) > 0 && can(project, "pii:read") && (
                <Button
                  variant="outline"
                  loading={unmatched.isPending}
                  onClick={() => unmatched.mutate({ env_id: env.id, id: x.id })}
                >
                  {t("bc.list_unmatched_download")}
                </Button>
              )}
              <Button variant="ghost" className="ms-auto" onClick={() => setDeleting(true)}>
                <Trash2 aria-hidden />
                {t("mk.delete")}
              </Button>
            </div>
          )}
          <Facts
            items={[
              [t("bc.list_members"), formatNumber(x.size)],
              [t("bc.list_id_kind"), label("idkind", x.id_kind)],
              ...(x.id_column ? [[t("bc.list_id_column"), x.id_column] as [string, string]] : []),
              ...(x.url
                ? [
                    [
                      t("bc.list_url"),
                      <span key="url" className="font-mono text-mono">
                        {x.url}
                      </span>,
                    ] as [string, ReactNode],
                  ]
                : []),
              ...(x.next_refresh_at
                ? [
                    [t("bc.list_next_refresh"), formatDateTime(x.next_refresh_at)] as [
                      string,
                      string,
                    ],
                  ]
                : []),
              ...(x.columns.length
                ? [
                    [t("bc.list_columns"), x.columns.map((c) => `list.${c}`).join(", ")] as [
                      string,
                      string,
                    ],
                  ]
                : []),
            ]}
          />
          {i && (
            <section className="flex flex-col gap-2">
              <h3 className="text-section">{t("bc.list_last_import")}</h3>
              {i.error && <p className="text-body text-destructive-foreground">{i.error}</p>}
              <Facts
                items={[
                  [t("bc.list_rows_n"), formatNumber(i.rows ?? 0)],
                  [t("bc.list_matched"), formatNumber(i.matched ?? 0)],
                  [t("bc.list_unmatched_n"), formatNumber(i.unmatched ?? 0)],
                  [t("bc.list_invalid"), formatNumber(i.invalid ?? 0)],
                  [t("bc.list_duplicates"), formatNumber(i.duplicates ?? 0)],
                  ...((i.created ?? 0) > 0
                    ? [
                        [t("bc.list_created_profiles"), formatNumber(i.created ?? 0)] as [
                          string,
                          string,
                        ],
                      ]
                    : []),
                  ...(i.finished_at
                    ? [[t("bc.list_finished"), formatDateTime(i.finished_at)] as [string, string]]
                    : []),
                ]}
              />
            </section>
          )}
          {members.isError ? (
            <QueryError error={members.error} retry={() => members.refetch()} />
          ) : (
            <DataGrid
              label={t("bc.list_members")}
              columns={cols}
              rows={members.data?.pages.flatMap((p) => p.members)}
              rowKey={(m) => m.id_hash}
              loading={members.isPending}
              paging={members}
              controls={false}
            />
          )}
        </SheetBody>
      </SheetPopup>
      {reupload && <ListDialog list={x} onClose={() => setReupload(false)} />}
      <ConfirmDialog
        open={deleting}
        onOpenChange={setDeleting}
        title={t("bc.list_delete_title", { name: x.name })}
        description={t("bc.list_delete_body")}
        confirmLabel={t("mk.delete")}
        pending={del.isPending}
        onConfirm={() => del.mutate({ env_id: env.id, id: x.id })}
      />
    </Sheet>
  );
}
