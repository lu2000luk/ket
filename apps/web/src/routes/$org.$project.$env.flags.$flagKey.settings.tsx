// Flag definition settings (project level, 05 §2.1, §7.2): name, description, lifecycle, owner, expiry, tags, client
// visibility; renaming the key; archive (served unchanged for 30 days, OD-49) and restore.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { Choice } from "@/components/flags/choice";
import { useFlag } from "@/components/flags/use-flag";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { type EnvFlag, FLAG_KEY } from "@/lib/flags";
import { formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/settings")({
  component: Settings,
});

function Settings() {
  const { env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  return <SettingsForm key={f.key} flag={f} />;
}

const tagsText = (tags: string[]) => tags.join(", ");
const parseTags = (s: string) => [
  ...new Set(
    s
      .split(",")
      .map((x) => x.trim())
      .filter(Boolean),
  ),
];

function SettingsForm({ flag: f }: { flag: EnvFlag }) {
  const { me, org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const canWrite = can(project, "flags:write");
  const [form, setForm] = useState({
    name: f.name,
    description: f.description ?? "",
    lifecycle: f.lifecycle,
    owner_member_id: f.owner_member_id ?? "",
    expires_on: f.expires_on ?? "",
    tags: tagsText(f.tags),
    client_visible: f.client_visible,
  });
  const [newKey, setNewKey] = useState(f.key);
  const [archive, setArchive] = useState(false);
  const set = <K extends keyof typeof form>(k: K, v: (typeof form)[K]) =>
    setForm((x) => ({ ...x, [k]: v }));

  const save = useOpMutation("flags.update_definition", {
    onSuccess: () => toast.success(t("flags.definition_saved")),
  });
  const rename = useOpMutation("flags.update_definition", {
    onSuccess: () => {
      toast.success(t("flags.renamed", { key: newKey }));
      void navigate({
        href: `/${org.slug}/${project.slug}/${env.slug}/flags/${encodeURIComponent(newKey)}/settings`,
        replace: true,
      });
    },
  });
  const archiveOp = useOpMutation("flags.archive", {
    onSuccess: () => {
      setArchive(false);
      toast.success(t("flags.archived_done"));
    },
  });
  const restore = useOpMutation("flags.restore", {
    onSuccess: () => toast.success(t("flags.restored_done")),
    onError: (e) => toast.error(e),
  });

  const ids = { project_id: project.id, key: f.key };
  const tags = parseTags(form.tags);
  const problems = [
    form.name.trim() === "" && t("flags.problem_name"),
    (tags.length > 20 || tags.some((x) => x.length > 64)) && t("flags.problem_tags"),
  ].filter(Boolean) as string[];

  return (
    <div className="flex flex-col gap-4">
      <Card>
        <CardHeader>
          <CardTitle>{t("flags.details")}</CardTitle>
        </CardHeader>
        <CardPanel>
          <fieldset disabled={!canWrite} className="grid max-w-2xl gap-4">
            <Field>
              <FieldLabel>{t("flags.name")}</FieldLabel>
              <Input value={form.name} onChange={(e) => set("name", e.target.value)} />
            </Field>
            <Field>
              <FieldLabel>{t("flags.lifecycle")}</FieldLabel>
              <Choice
                label={t("flags.lifecycle")}
                className="max-w-xs"
                value={form.lifecycle}
                options={[
                  ["temporary", t("flags.temporary")],
                  ["permanent", t("flags.permanent")],
                ]}
                onChange={(v) => set("lifecycle", v)}
              />
              <FieldDescription>{t("flags.lifecycle_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("flags.owner")}</FieldLabel>
              <div className="flex flex-wrap gap-2">
                <Input
                  className="max-w-xs font-mono"
                  placeholder="mem_…"
                  value={form.owner_member_id}
                  onChange={(e) => set("owner_member_id", e.target.value.trim())}
                />
                <Button variant="outline" onClick={() => set("owner_member_id", me.member.id)}>
                  {t("flags.owner_me")}
                </Button>
              </div>
            </Field>
            <Label className="flex items-start gap-3">
              <Switch
                checked={form.client_visible}
                onCheckedChange={(c) => set("client_visible", c)}
              />
              <span className="flex flex-col">
                <span>{t("flags.client_visible")}</span>
                <span className="text-muted-foreground text-xs">
                  {t("flags.client_visible_help")}
                </span>
              </span>
            </Label>
            <OptionalFields>
              <OptionalField label={t("flags.description")} set={!!f.description}>
                <Field>
                  <FieldLabel>{t("flags.description")}</FieldLabel>
                  <Textarea
                    rows={2}
                    value={form.description}
                    onChange={(e) => set("description", e.target.value)}
                  />
                </Field>
              </OptionalField>
              {form.lifecycle === "temporary" && (
                <OptionalField label={t("flags.expires_on")} set={!!f.expires_on}>
                  <Field>
                    <FieldLabel>{t("flags.expires_on")}</FieldLabel>
                    <Input
                      type="date"
                      className="max-w-xs"
                      value={form.expires_on}
                      onChange={(e) => set("expires_on", e.target.value)}
                    />
                  </Field>
                </OptionalField>
              )}
              <OptionalField label={t("flags.tags")} set={(f.tags ?? []).length > 0}>
                <Field>
                  <FieldLabel>{t("flags.tags")}</FieldLabel>
                  <Input value={form.tags} onChange={(e) => set("tags", e.target.value)} />
                  <FieldDescription>{t("flags.tags_help")}</FieldDescription>
                </Field>
              </OptionalField>
            </OptionalFields>
            {problems.length > 0 && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {problems.join(" · ")}
              </p>
            )}
            {save.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(save.error)}
              </p>
            )}
            <div>
              <Button
                disabled={problems.length > 0}
                loading={save.isPending}
                onClick={() => {
                  const expires = form.lifecycle === "temporary" ? form.expires_on : "";
                  // emptied fields are unset explicitly: an omitted field keeps its stored value
                  const clear = [
                    !form.owner_member_id && f.owner_member_id && "owner_member_id",
                    !expires && f.expires_on && "expires_on",
                    !form.description && f.description && "description",
                  ].filter(Boolean);
                  save.mutate({
                    ...ids,
                    name: form.name.trim(),
                    lifecycle: form.lifecycle,
                    tags,
                    client_visible: form.client_visible,
                    ...(form.description ? { description: form.description } : {}),
                    ...(form.owner_member_id ? { owner_member_id: form.owner_member_id } : {}),
                    ...(expires ? { expires_on: expires } : {}),
                    ...(clear.length ? { clear } : {}),
                  });
                }}
              >
                {t("common.save")}
              </Button>
            </div>
          </fieldset>
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.rename")}</CardTitle>
          <CardDescription>{t("flags.rename_help")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <fieldset disabled={!canWrite} className="flex max-w-2xl flex-col gap-2">
            <div className="flex gap-2">
              <Input
                aria-label={t("flags.new_key")}
                aria-invalid={!FLAG_KEY.test(newKey) ? true : undefined}
                className="max-w-xs font-mono"
                value={newKey}
                onChange={(e) => setNewKey(e.target.value)}
              />
              <Button
                variant="outline"
                disabled={newKey === f.key || !FLAG_KEY.test(newKey)}
                loading={rename.isPending}
                onClick={() => rename.mutate({ ...ids, new_key: newKey })}
              >
                {t("flags.rename_submit")}
              </Button>
            </div>
            {!FLAG_KEY.test(newKey) && (
              <p className="text-destructive-foreground text-sm">{t("flags.key_help")}</p>
            )}
            {rename.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(rename.error)}
              </p>
            )}
          </fieldset>
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{f.archived_at ? t("flags.restore") : t("flags.archive")}</CardTitle>
          <CardDescription>
            {f.archived_at
              ? t("flags.restore_help", { at: formatDateTime(f.archived_at) })
              : t("flags.archive_help")}
          </CardDescription>
        </CardHeader>
        <CardPanel>
          {f.archived_at ? (
            <Button
              variant="outline"
              disabled={!canWrite}
              loading={restore.isPending}
              onClick={() => restore.mutate(ids)}
            >
              {t("flags.restore")}
            </Button>
          ) : (
            <Button
              variant="destructive-outline"
              disabled={!canWrite}
              onClick={() => setArchive(true)}
            >
              {t("flags.archive")}
            </Button>
          )}
        </CardPanel>
      </Card>

      <AlertDialog open={archive} onOpenChange={setArchive}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.archive_title", { key: f.key })}</AlertDialogTitle>
            <AlertDialogDescription>{t("flags.archive_help")}</AlertDialogDescription>
          </AlertDialogHeader>
          {archiveOp.isError && (
            <p role="alert" className="px-6 text-destructive-foreground text-sm">
              {errorMessage(archiveOp.error)}
            </p>
          )}
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={archiveOp.isPending}
              onClick={() => archiveOp.mutate(ids)}
            >
              {t("flags.archive")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}
