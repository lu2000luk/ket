// `/settings/environments/$envId` (08 §2.5, P): name, kind, retention; the opt-in read-only identity link to
// another environment's users (OD-31); protection (approval gate); identity token secrets.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  ConfirmButton,
  envKinds,
  Loaded,
  OpSettings,
  Section,
  SettingsForm,
  SettingsPage,
  ShownOnce,
  useSave,
  when,
} from "@/components/settings/kit";
import { NotFound } from "@/components/states";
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
              <OpSettings
                value={e}
                update="environments.update"
                input={{ env_id: envId }}
                canWrite={admin}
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
      {can(project, "secrets:read") && <IdentitySecrets envId={envId} project={project} />}
    </SettingsPage>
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
        <Button
          className="mt-4"
          loading={save.isPending}
          onClick={() => save.mutate({ env_id: env.id, require_approval: gates })}
        >
          {t("common.save")}
        </Button>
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
