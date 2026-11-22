// `/settings/environments/$envId` (08 §2.5, P): name, kind, retention; the opt-in read-only identity link to
// another environment's users (OD-31); protection (approval gate); identity token secrets.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  ConfirmButton,
  envKinds,
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  ShownOnce,
  shortensRetention,
  useSave,
  when,
} from "@/components/settings/kit";
import { NotFound } from "@/components/states";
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
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can, type MeProject } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/environments/$envId")({
  component: EnvironmentSettings,
});

function EnvironmentSettings() {
  const { project } = Route.useRouteContext();
  const { envId } = Route.useParams();
  const target = project.environments.find((e) => e.id === envId);
  const q = useOpQuery<Schemas["EnvironmentDetail"]>(
    "environments.get",
    { env_id: envId },
    { enabled: !!target },
  );
  if (!target) return <NotFound />;
  const admin = can(project, "projects:admin");

  return (
    <SettingsPage title={target.name} description={t("settings.env_body")}>
      <Loaded q={q}>
        {(e) => (
          <>
            <Section title={t("settings.general")}>
              <EnvGeneral
                env={e}
                admin={admin}
                fields={[
                  { name: "name", label: t("settings.name"), kind: "text", required: true },
                  { name: "kind", label: t("settings.kind"), kind: "select", options: envKinds() },
                  {
                    name: "retention_days",
                    label: t("settings.retention_days"),
                    kind: "number",
                    min: 1,
                    help: t("settings.retention_help"),
                  },
                ]}
              />
            </Section>
            <IdentityLink env={e} project={project} admin={admin} />
            <Protection env={e} admin={admin} />
          </>
        )}
      </Loaded>
      {/* keyed so a shown-once secret never carries over to another environment's page */}
      {can(project, "secrets:read") && (
        <IdentitySecrets key={envId} envId={envId} project={project} />
      )}
    </SettingsPage>
  );
}

/** environments.update; shortening retention drops data at the next cleanup, so it asks first. */
function EnvGeneral({
  env,
  admin,
  fields,
}: {
  env: Schemas["EnvironmentDetail"];
  admin: boolean;
  fields: FieldSpec[];
}) {
  const save = useSave("environments.update");
  const [pending, setPending] = useState<Record<string, unknown> | null>(null);
  const run = (c: Record<string, unknown>) => save.mutate({ env_id: env.id, ...c });
  return (
    <>
      <SettingsForm
        key={JSON.stringify(env)}
        value={env}
        fields={fields}
        disabled={!admin}
        pending={save.isPending}
        onSave={(c) =>
          shortensRetention(env.retention_days, c.retention_days) ? setPending(c) : run(c)
        }
      />
      <AlertDialog open={pending !== null} onOpenChange={(o) => !o && setPending(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("settings.retention_confirm_title")}</AlertDialogTitle>
            <AlertDialogDescription>
              {t("settings.retention_confirm_body", {
                days: String(pending?.retention_days ?? ""),
              })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              onClick={() => {
                if (pending) run(pending);
                setPending(null);
              }}
            >
              {t("common.save")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </>
  );
}

function IdentityLink({
  env,
  project,
  admin,
}: {
  env: Schemas["EnvironmentDetail"];
  project: MeProject;
  admin: boolean;
}) {
  const save = useSave("environments.set_identity_link");
  const others = project.environments.filter((o) => o.id !== env.id);
  const none = "__none";
  return (
    <Section title={t("settings.identity_link")} description={t("settings.identity_link_body")}>
      <SettingsForm
        key={env.identity_link_env_id ?? none}
        value={{ link: env.identity_link_env_id ?? none }}
        disabled={!admin}
        pending={save.isPending}
        fields={[
          {
            name: "link",
            label: t("settings.identity_link_target"),
            kind: "select",
            options: [
              { value: none, label: t("settings.no_link") },
              ...others.map((o) => ({ value: o.id, label: o.name })),
            ],
          },
        ]}
        onSave={(c) =>
          save.mutate({
            env_id: env.id,
            link_env_id: c.link === none ? null : (c.link as string),
          })
        }
      />
    </Section>
  );
}

const GATES = ["scripts:deploy", "flags:write"] as const;

function Protection({ env, admin }: { env: Schemas["EnvironmentDetail"]; admin: boolean }) {
  const [gates, setGates] = useState<string[]>(env.require_approval ?? []);
  const save = useSave("environments.protection_update");
  return (
    <Section title={t("settings.protection")} description={t("settings.protection_body")}>
      <fieldset className="flex flex-col gap-3">
        <legend className="sr-only">{t("settings.protection")}</legend>
        {GATES.map((g) => (
          <Label key={g} className="flex items-center gap-2">
            <Checkbox
              checked={gates.includes(g)}
              disabled={!admin}
              onCheckedChange={(c) =>
                setGates((cur) => (c ? [...cur, g] : cur.filter((x) => x !== g)))
              }
            />
            {t(g === "scripts:deploy" ? "settings.gate_deploy" : "settings.gate_flags")}
          </Label>
        ))}
      </fieldset>
      {admin && (
        <div className="mt-4">
          {(env.require_approval ?? []).some((g) => !gates.includes(g)) ? (
            <ConfirmButton
              variant="destructive"
              label={t("common.save")}
              title={t("settings.gate_remove_title")}
              description={t("settings.gate_remove_body")}
              confirmLabel={t("common.save")}
              pending={save.isPending}
              onConfirm={() => save.mutate({ env_id: env.id, require_approval: gates })}
            />
          ) : (
            <Button
              loading={save.isPending}
              onClick={() => save.mutate({ env_id: env.id, require_approval: gates })}
            >
              {t("common.save")}
            </Button>
          )}
        </div>
      )}
    </Section>
  );
}

function IdentitySecrets({ envId, project }: { envId: string; project: MeProject }) {
  const q = useOpQuery<Schemas["EnvironmentIdentity"]>("environments.identity_get", {
    env_id: envId,
  });
  const [secret, setSecret] = useState<string | null>(null);
  const rotate = useSave<Schemas["EnvironmentIdentitySecret"]>(
    "environments.identity_rotate",
    (r) => setSecret(r.secret ?? null),
  );
  const update = useSave("environments.identity_update");
  return (
    <Section
      title={t("settings.identity")}
      description={t("settings.identity_body")}
      actions={
        can(project, "secrets:reveal") && (
          <ConfirmButton
            label={t("settings.rotate")}
            title={t("settings.rotate_title")}
            description={t("settings.rotate_body")}
            pending={rotate.isPending}
            onConfirm={() => rotate.mutate({ env_id: envId })}
          />
        )
      }
    >
      {secret && <ShownOnce label={t("settings.secret_once")} secret={secret} />}
      <Loaded q={q}>
        {(d) => (
          <div className="flex flex-col gap-4">
            <Label className="flex items-center gap-2">
              <Switch
                checked={!!d.require_verified_identity}
                disabled={!can(project, "projects:admin") || update.isPending}
                onCheckedChange={(c) =>
                  update.mutate({ env_id: envId, require_verified_identity: c })
                }
              />
              {t("settings.require_verified")}
            </Label>
            <Table aria-label={t("settings.identity_keys")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("settings.kid")}</TableHead>
                  <TableHead>{t("settings.created")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.secrets ?? []).map((s, i) => (
                  <TableRow key={s.kid}>
                    <TableCell className="font-mono">
                      {s.kid}
                      {i === 0 && ` (${t("settings.active")})`}
                    </TableCell>
                    <TableCell>{when(s.created_at)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
        )}
      </Loaded>
    </Section>
  );
}
