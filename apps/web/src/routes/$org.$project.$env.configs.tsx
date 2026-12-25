// /configs (08 §2.5, 03 §11): config vars (`ctx.config.<key>`): project definitions (type, default,
// description) and per-env values, plus what this env resolves to.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Eraser, Pencil, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { ChoiceField, Json, Page, PageHeader } from "@/components/scripts/parts";
import { ConfirmButton } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogClose,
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
import { invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type Out, parseValue, type VarType } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/configs")({ component: Configs });

type ConfigVar = Out<"config_vars.get">;

const show = (v: unknown) =>
  v === undefined || v === null ? "" : typeof v === "string" ? v : JSON.stringify(v);

function Configs() {
  const { project, env } = Route.useRouteContext();
  const q = useOpAll<Out<"config_vars.list">>("config_vars.list", {
    project_id: project.id,
    limit: 200,
  });
  const resolved = useOpQuery<Out<"config_vars.resolve">>("config_vars.resolve", {
    env_id: env.id,
  });
  const [editing, setEditing] = useState<ConfigVar | "new" | null>(null);
  const write = can(project, "config:write");

  return (
    <Page>
      <PageHeader
        title={t("configs.title")}
        actions={
          write && (
            <Button onClick={() => setEditing("new")}>
              <Plus aria-hidden />
              {t("configs.new")}
            </Button>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : !q.data ? (
        <Skeleton className="h-40 w-full" />
      ) : (q.data.config_vars ?? []).length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("configs.empty")}</p>
      ) : (
        <Table aria-label={t("configs.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("configs.key")}</TableHead>
              <TableHead>{t("configs.type")}</TableHead>
              <TableHead>{t("configs.default")}</TableHead>
              <TableHead>{t("configs.value_in", { env: env.name })}</TableHead>
              <TableHead>
                <span className="sr-only">{t("versions.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(q.data.config_vars ?? []).map((v) => (
              <VarRow key={v.id} v={v} write={write} onEdit={() => setEditing(v)} />
            ))}
          </TableBody>
        </Table>
      )}
      <Card>
        <CardHeader>
          <CardTitle>{t("configs.resolved", { env: env.name })}</CardTitle>
        </CardHeader>
        <CardPanel>
          {resolved.data ? (
            <Json value={resolved.data.vars ?? {}} />
          ) : resolved.isError ? (
            <QueryError error={resolved.error} retry={() => resolved.refetch()} className="" />
          ) : (
            <Skeleton className="h-16" />
          )}
        </CardPanel>
      </Card>
      {editing && (
        <VarDialog v={editing === "new" ? null : editing} onClose={() => setEditing(null)} />
      )}
    </Page>
  );
}

function VarRow({ v, write, onEdit }: { v: ConfigVar; write: boolean; onEdit: () => void }) {
  const { env } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const current = v.values?.find((x) => x.env_id === env.id);
  const [text, setText] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const type = (v.type ?? "string") as VarType;
  const value = text ?? show(current?.value);
  const parsed = parseValue(type, value);

  async function call(name: "config_vars.set_value" | "config_vars.unset_value", input: object) {
    setBusy(true);
    try {
      await api.op(name, { env_id: env.id, key: v.key, ...input });
      setText(null);
      await invalidateOp(qc, "config_vars.list");
      toast.success(t("configs.saved", { key: v.key ?? "" }));
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <ActionRow
      actions={[
        write && {
          id: "edit",
          label: t("configs.edit"),
          icon: <Pencil aria-hidden />,
          onSelect: onEdit,
        },
      ]}
      menu={[
        // the row's own field has the same button
        write &&
          !!current && {
            id: "unset",
            label: t("configs.unset_action"),
            icon: <Eraser aria-hidden />,
            onSelect: () => void call("config_vars.unset_value", {}),
          },
        copyAction("copy-key", t("menu.copy_name"), v.key ?? ""),
        !!current && copyAction("copy-value", t("json.copy_value"), show(current.value)),
      ]}
    >
      <TableCell>
        <code className="font-medium">{v.key}</code>
        {v.description && <div className="text-muted-foreground text-xs">{v.description}</div>}
      </TableCell>
      <TableCell>
        <KindLabel set="var_type" value={type} />
      </TableCell>
      <TableCell className="font-mono text-xs">{show(v.default) || "—"}</TableCell>
      <TableCell>
        <form
          className="flex items-center gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            if (parsed.ok) void call("config_vars.set_value", { value: parsed.value });
          }}
        >
          <Input
            aria-label={t("configs.value_of", { key: v.key ?? "" })}
            aria-invalid={!parsed.ok && value !== ""}
            value={value}
            placeholder={t("configs.unset")}
            onChange={(e) => setText(e.target.value)}
            disabled={!write}
            className="w-56 font-mono"
          />
          {write && text !== null && (
            <Button type="submit" size="xs" disabled={!parsed.ok} loading={busy}>
              {t("common.save")}
            </Button>
          )}
          {write && current && text === null && (
            <Button
              type="button"
              size="xs"
              variant="ghost"
              loading={busy}
              onClick={() => void call("config_vars.unset_value", {})}
            >
              {t("configs.unset_action")}
            </Button>
          )}
        </form>
      </TableCell>
    </ActionRow>
  );
}

function VarDialog({ v, onClose }: { v: ConfigVar | null; onClose: () => void }) {
  const { project } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const [key, setKey] = useState(v?.key ?? "");
  const [type, setType] = useState<VarType>((v?.type as VarType) ?? "string");
  const [def, setDef] = useState(show(v?.default));
  const [description, setDescription] = useState(v?.description ?? "");
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    const d = def === "" ? null : parseValue(type, def);
    if (d && !d.ok) return setError(t("configs.bad_default", { type }));
    setBusy(true);
    setError(null);
    try {
      const dv = d?.ok ? { default: d.value } : {};
      if (v)
        await api.op("config_vars.update", {
          project_id: project.id,
          key: v.key,
          ...(key !== v.key ? { new_key: key } : {}),
          type,
          description,
          ...(d ? dv : { clear_default: true }),
        });
      else
        await api.op("config_vars.create", {
          project_id: project.id,
          key,
          type,
          ...(description ? { description } : {}),
          ...dv,
        });
      await invalidateOp(qc, "config_vars.list");
      onClose();
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  async function remove() {
    if (!v) return;
    try {
      await api.op("config_vars.delete", { project_id: project.id, key: v.key });
      await invalidateOp(qc, "config_vars.list");
      onClose();
    } catch (err) {
      setError(err);
    }
  }

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>
              {v ? t("configs.edit_title", { key: v.key ?? "" }) : t("configs.new")}
            </DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("configs.key")}</FieldLabel>
              <Input
                value={key}
                onChange={(e) => setKey(e.target.value)}
                pattern="[A-Za-z_][A-Za-z0-9_]{0,63}"
                required
              />
              {v && key !== v.key && (
                <FieldDescription>{t("configs.rename_note")}</FieldDescription>
              )}
            </Field>
            <ChoiceField
              label={t("configs.type")}
              value={type}
              onChange={(x) => setType(x as VarType)}
              choices={kindOptions("var_type")}
            />
            <Field>
              <FieldLabel>{t("configs.default")}</FieldLabel>
              <Input value={def} onChange={(e) => setDef(e.target.value)} className="font-mono" />
            </Field>
            <OptionalFields>
              <OptionalField label={t("scripts.description_label")} set={!!v?.description}>
                <Field>
                  <FieldLabel>{t("scripts.description_label")}</FieldLabel>
                  <Input value={description} onChange={(e) => setDescription(e.target.value)} />
                </Field>
              </OptionalField>
            </OptionalFields>
            <ErrorFix error={error} className="text-sm" />
          </DialogPanel>
          <DialogFooter>
            {v && (
              <ConfirmButton
                size="default"
                label={t("configs.delete")}
                title={t("configs.delete_title", { key: v.key ?? "" })}
                description={t("configs.delete_body")}
                onConfirm={() => void remove()}
              />
            )}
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
