// A user's User Store (OD-18, `UserKV`): entries by prefix, add/edit (JSON value, TTL, compare-and-set on the
// version read) and delete. users.kv_list / kv_set / kv_delete.
import { Pencil, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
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
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { type KvEntry, showValue, useOpPages } from "@/lib/data";
import { formatDateTime, t } from "@/lib/i18n";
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
  const entries = q.data?.pages.flatMap((p) => p.entries) ?? [];

  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-end gap-2">
        <Field className="w-64">
          <FieldLabel>{t("kv.prefix")}</FieldLabel>
          <Input
            type="search"
            value={prefix}
            onChange={(e) => setPrefix(e.target.value)}
            placeholder="settings."
          />
        </Field>
        {canWrite && (
          <Button onClick={() => setEditing("new")}>
            <Plus aria-hidden />
            {t("kv.add")}
          </Button>
        )}
      </div>
      {q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : entries.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("kv.empty")}</p>
      ) : (
        <Table aria-label={t("kv.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("kv.key")}</TableHead>
              <TableHead>{t("kv.value")}</TableHead>
              <TableHead className="text-end">{t("kv.version")}</TableHead>
              <TableHead>{t("kv.expires")}</TableHead>
              {canWrite && (
                <TableHead>
                  <span className="sr-only">{t("data.actions")}</span>
                </TableHead>
              )}
            </TableRow>
          </TableHeader>
          <TableBody>
            {entries.map((e) => (
              <TableRow key={e.key}>
                <TableCell className="font-mono">{e.key}</TableCell>
                <TableCell className="max-w-96 truncate font-mono" title={showValue(e.value)}>
                  {showValue(e.value)}
                </TableCell>
                <TableCell className="text-end tabular-nums">{e.version ?? "—"}</TableCell>
                <TableCell>{e.expires_at ? formatDateTime(e.expires_at) : "—"}</TableCell>
                {canWrite && (
                  <TableCell className="text-end">
                    {/* `$` keys are reserved: users.kv_set and kv_delete reject them */}
                    {!e.key.startsWith("$") && (
                      <Button
                        size="icon-sm"
                        variant="ghost"
                        aria-label={t("kv.edit_label", { key: e.key })}
                        onClick={() => setEditing(e)}
                      >
                        <Pencil aria-hidden />
                      </Button>
                    )}
                    {!e.key.startsWith("$") && (
                      <Button
                        size="icon-sm"
                        variant="ghost"
                        aria-label={t("kv.delete_label", { key: e.key })}
                        onClick={() => setDeleting(e)}
                      >
                        <Trash2 aria-hidden />
                      </Button>
                    )}
                  </TableCell>
                )}
              </TableRow>
            ))}
          </TableBody>
        </Table>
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
