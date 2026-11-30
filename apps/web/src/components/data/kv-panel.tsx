// A user's User Store (OD-18, `UserKV`): entries by prefix, add/edit (JSON value, TTL, compare-and-set on the
// version read) and delete, on the house DataGrid. users.kv_list / kv_set / kv_delete.
import { Pencil, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { EmptyState, QueryError } from "@/components/states";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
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
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { type KvEntry, showValue, useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { Confirm, LoadMore } from "./parts";

export function KvPanel({
  envId,
  userId,
  canWrite,
}: {
  envId: string;
  userId: string;
  canWrite: boolean;
}) {
  const [prefix, setPrefix] = useState("");
  const [editing, setEditing] = useState<KvEntry | "new" | null>(null);
  const [deleting, setDeleting] = useState<KvEntry | null>(null);
  const q = useOpPages<{ entries: KvEntry[]; next?: string | null }>("users.kv_list", {
    env_id: envId,
    user_id: userId,
    limit: 100,
    ...(prefix ? { prefix } : {}),
  });
  const del = useOpMutation("users.kv_delete", {
    onSuccess: () => {
      toast.success(t("kv.deleted"));
      setDeleting(null);
    },
    onError: (e) => toast.error(e),
  });
  const entries = q.data?.pages.flatMap((p) => p.entries);
  const columns: Column<KvEntry>[] = [
    {
      id: "key",
      header: t("kv.key"),
      cell: (e) => <CopyValue value={e.key} />,
      title: (e) => e.key,
      className: "w-auto max-w-64",
    },
    {
      id: "value",
      header: t("kv.value"),
      cell: (e) => <span className="font-mono text-mono">{showValue(e.value)}</span>,
      title: (e) => showValue(e.value),
      className: "w-full max-w-0",
    },
    {
      id: "version",
      header: t("kv.version"),
      numeric: true,
      cell: (e) => e.version ?? "—",
    },
    {
      id: "expires",
      header: t("kv.expires"),
      cell: (e) => (e.expires_at ? <Ago iso={e.expires_at} /> : t("user.never")),
    },
    ...(canWrite
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("data.actions")}</span>,
            label: t("data.actions"),
            hideable: false,
            className: "w-px text-end",
            // `$` keys are reserved: users.kv_set and kv_delete reject them
            cell: (e: KvEntry) =>
              e.key.startsWith("$") ? null : (
                <span className="flex justify-end gap-0.5">
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("kv.edit_label", { key: e.key })}
                    title={t("kv.edit_label", { key: e.key })}
                    onClick={() => setEditing(e)}
                  >
                    <Pencil aria-hidden />
                  </Button>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("kv.delete_label", { key: e.key })}
                    title={t("kv.delete_label", { key: e.key })}
                    onClick={() => setDeleting(e)}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </span>
              ),
          },
        ]
      : []),
  ];

  return (
    <div className="flex flex-col gap-3">
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="user-store"
          label={t("kv.title")}
          columns={columns}
          rows={q.isPending ? undefined : entries}
          rowKey={(e) => e.key}
          loading={q.isPending}
          onOpen={canWrite ? (e) => !e.key.startsWith("$") && setEditing(e) : undefined}
          toolbar={
            <>
              <Input
                type="search"
                size="sm"
                aria-label={t("kv.prefix")}
                placeholder={t("kv.prefix_placeholder")}
                className="max-w-64"
                value={prefix}
                onChange={(e) => setPrefix(e.target.value)}
              />
              {canWrite && (
                <Button size="sm" variant="outline" onClick={() => setEditing("new")}>
                  <Plus aria-hidden />
                  {t("kv.add")}
                </Button>
              )}
            </>
          }
          empty={
            <EmptyState
              variant={prefix ? "no-results" : "first-run"}
              title={prefix ? t("kv.no_match") : t("kv.empty")}
              description={prefix ? t("kv.no_match_body") : t("kv.empty_body")}
            />
          }
        />
      )}
      <LoadMore q={q} />
      <KvDialog envId={envId} userId={userId} entry={editing} onClose={() => setEditing(null)} />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("kv.delete_title", { key: deleting?.key ?? "" })}
        description={t("kv.delete_body")}
        action={t("kv.delete")}
        loading={del.isPending}
        onConfirm={() =>
          deleting &&
          del.mutate({
            env_id: envId,
            user_id: userId,
            key: deleting.key,
            ...(deleting.version != null ? { if_match: deleting.version } : {}),
          })
        }
      />
    </div>
  );
}

function KvDialog({
  envId,
  userId,
  entry,
  onClose,
}: {
  envId: string;
  userId: string;
  entry: KvEntry | "new" | null;
  onClose: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const set = useOpMutation("users.kv_set", {
    onSuccess: () => {
      toast.success(t("kv.saved"));
      onClose();
    },
    onError: (e) => setError(errorMessage(e)),
  });
  const existing = entry && entry !== "new" ? entry : null;

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    let value: unknown;
    try {
      value = JSON.parse(String(f.get("value")));
    } catch {
      setError(t("kv.bad_json"));
      return;
    }
    const ttl = Number(f.get("ttl") || 0);
    setError(null);
    set.mutate({
      env_id: envId,
      user_id: userId,
      key: existing?.key ?? String(f.get("key")),
      value,
      ...(ttl > 0 ? { ttl_ms: ttl * 1000 } : {}),
      // compare-and-set on the version shown, so a concurrent write is not overwritten
      if_match: existing ? (existing.version ?? undefined) : 0,
    });
  }

  return (
    <Dialog
      open={!!entry}
      onOpenChange={(o) => {
        if (!o) {
          setError(null);
          onClose();
        }
      }}
    >
      <DialogPopup className="max-w-lg">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>
              {existing ? t("kv.edit_title", { key: existing.key }) : t("kv.add")}
            </DialogTitle>
            <DialogDescription>{t("kv.dialog_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {!existing && (
              <Field>
                <FieldLabel>{t("kv.key")}</FieldLabel>
                <Input name="key" required maxLength={200} pattern="[^$].*" />
              </Field>
            )}
            <Field>
              <FieldLabel>{t("kv.value_json")}</FieldLabel>
              <Textarea
                name="value"
                className="font-mono"
                rows={6}
                spellCheck={false}
                defaultValue={existing ? JSON.stringify(existing.value, null, 2) : '""'}
              />
            </Field>
            <OptionalFields>
              <OptionalField label={t("kv.ttl")}>
                <Field>
                  <FieldLabel>{t("kv.ttl")}</FieldLabel>
                  <Input name="ttl" type="number" min={0} />
                  <FieldDescription>{t("kv.ttl_help")}</FieldDescription>
                </Field>
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={set.isPending}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
