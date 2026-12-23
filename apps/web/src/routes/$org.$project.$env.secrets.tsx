// /secrets (08 §2.5, 03 §11): project secrets with per-env values that are write-only after creation (only a
// fingerprint shows a change); set or rotate this env's value, reveal it (audited), delete the secret.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Eye, KeyRound, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader, When } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CodeBlock } from "@/components/ui/code-block";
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
import { Field, FieldLabel } from "@/components/ui/field";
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
import { invalidateOp, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/secrets")({ component: Secrets });

type Secret = Out<"secrets.list">["secrets"] extends (infer S)[] | undefined ? S : never;

function Secrets() {
  const { project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpQuery<Out<"secrets.list">>("secrets.list", { project_id: project.id, limit: 200 });
  const [dialog, setDialog] = useState<{ kind: "new" } | { kind: "set"; s: Secret } | null>(null);
  const [revealed, setRevealed] = useState<{ name: string; value: string } | null>(null);
  const reveal = useOpMutation<Out<"secrets.reveal">>("secrets.reveal", {
    onSuccess: (r) => setRevealed({ name: r.name ?? "", value: r.value ?? "" }),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("secrets.delete", {
    onSuccess: () => invalidateOp(qc, "secrets.list"),
    onError: (e) => toast.error(e),
  });
  const write = can(project, "secrets:write");

  return (
    <Page>
      <PageHeader
        title={t("secrets.title")}
        actions={
          write && (
            <Button onClick={() => setDialog({ kind: "new" })}>
              <Plus aria-hidden />
              {t("secrets.new")}
            </Button>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : (q.data.secrets ?? []).length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("secrets.empty")}</p>
      ) : (
        <Table aria-label={t("secrets.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("secrets.name")}</TableHead>
              <TableHead>{t("secrets.in_env", { env: env.name })}</TableHead>
              <TableHead>{t("secrets.other_envs")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("versions.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(q.data.secrets ?? []).map((s) => {
              const here = s.values?.find((v) => v.env_id === env.id);
              return (
                <ActionRow
                  key={s.id}
                  actions={[
                    write && {
                      id: "set",
                      label: here ? t("secrets.rotate") : t("secrets.set"),
                      icon: <KeyRound aria-hidden />,
                      onSelect: () => setDialog({ kind: "set", s }),
                    },
                    here &&
                      can(project, "secrets:reveal") && {
                        id: "reveal",
                        label: t("secrets.reveal"),
                        icon: <Eye aria-hidden />,
                        onSelect: () =>
                          reveal.mutate({ project_id: project.id, env_id: env.id, name: s.name }),
                      },
                    write && {
                      id: "delete",
                      label: t("secrets.delete"),
                      name: t("secrets.delete_named", { name: s.name ?? "" }),
                      icon: <Trash2 aria-hidden />,
                      destructive: true,
                      confirm: {
                        title: t("secrets.delete_title", { name: s.name ?? "" }),
                        description: t("secrets.delete_body"),
                        typed: s.name,
                      },
                      onSelect: () => remove.mutate({ project_id: project.id, name: s.name }),
                    },
                  ]}
                  menu={[copyAction("copy-name", t("menu.copy_name"), s.name ?? "")]}
                >
                  <TableCell>
                    <code className="font-medium">{s.name}</code>
                    {s.description && (
                      <div className="text-muted-foreground text-xs">{s.description}</div>
                    )}
                  </TableCell>
                  <TableCell className="text-xs">
                    {here ? (
                      <>
                        <code>{here.fingerprint}</code> · v{here.version} ·{" "}
                        <When at={here.updated_at} />
                      </>
                    ) : (
                      <span className="text-muted-foreground">{t("secrets.not_set")}</span>
                    )}
                  </TableCell>
                  <TableCell className="text-xs">
                    {(s.values ?? [])
                      .filter((v) => v.env_id !== env.id)
                      .map(
                        (v) =>
                          project.environments.find((e) => e.id === v.env_id)?.name ?? v.env_id,
                      )
                      .join(", ") || "—"}
                  </TableCell>
                </ActionRow>
              );
            })}
          </TableBody>
        </Table>
      )}
      {dialog && (
        <SecretDialog
          secret={dialog.kind === "set" ? dialog.s : null}
          onClose={() => setDialog(null)}
        />
      )}
      <Dialog open={!!revealed} onOpenChange={(o) => !o && setRevealed(null)}>
        <DialogPopup>
          <DialogHeader>
            <DialogTitle>{t("secrets.revealed", { name: revealed?.name ?? "" })}</DialogTitle>
            <DialogDescription>{t("secrets.revealed_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <CodeBlock label={revealed?.name ?? ""} text={revealed?.value ?? ""} />
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button />}>{t("common.close")}</DialogClose>
          </DialogFooter>
        </DialogPopup>
      </Dialog>
    </Page>
  );
}

function SecretDialog({ secret, onClose }: { secret: Secret | null; onClose: () => void }) {
  const { project, env } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [value, setValue] = useState("");
  const [revoke, setRevoke] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      if (secret)
        await api.op("secrets.rotate", {
          project_id: project.id,
          env_id: env.id,
          name: secret.name,
          value,
          ...(revoke ? { revoke_previous: true } : {}),
        });
      else
        await api.op("secrets.create", {
          project_id: project.id,
          name,
          ...(description ? { description } : {}),
          ...(value ? { values: { [env.id]: value } } : {}),
        });
      setValue("");
      await invalidateOp(qc, "secrets.list");
      onClose();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit} autoComplete="off">
          <DialogHeader>
            <DialogTitle>
              {secret
                ? t("secrets.set_title", { name: secret.name ?? "", env: env.name })
                : t("secrets.new")}
            </DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            {!secret && (
              <Field>
                <FieldLabel>{t("secrets.name")}</FieldLabel>
                <Input
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  pattern="[A-Za-z_][A-Za-z0-9_\-]{0,63}"
                  required
                />
              </Field>
            )}
            <Field>
              <FieldLabel>{t("secrets.value_in", { env: env.name })}</FieldLabel>
              <Input
                type="password"
                value={value}
                onChange={(e) => setValue(e.target.value)}
                required={!!secret}
                autoComplete="new-password"
              />
            </Field>
            {!secret && (
              <OptionalFields>
                <OptionalField label={t("scripts.description_label")}>
                  <Field>
                    <FieldLabel>{t("scripts.description_label")}</FieldLabel>
                    <Input value={description} onChange={(e) => setDescription(e.target.value)} />
                  </Field>
                </OptionalField>
              </OptionalFields>
            )}
            {secret && (
              <div className="flex items-center gap-2 text-sm">
                <Checkbox
                  checked={revoke}
                  onCheckedChange={(v) => setRevoke(v === true)}
                  aria-label={t("secrets.revoke_previous")}
                />
                {t("secrets.revoke_previous")}
              </div>
            )}
            <ErrorFix error={error} className="text-sm" />
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={busy}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
