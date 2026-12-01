// `/settings/environments/$envId` (08 §2.5, P): name, kind, retention; the opt-in read-only identity link to
// another environment's users (OD-31); protection (approval gate); identity token secrets.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  Ago,
  ConfirmButton,
  ConfirmDialog,
  EnvKind,
  envKinds,
  envSwitchFields,
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  ShownOnce,
  shortensRetention,
  useSave,
} from "@/components/settings/kit";
import { NotFound } from "@/components/states";
import { StatusBadge as Status } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can, type MeProject } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/environments/$envId")({
  component: EnvironmentSettings,
});

function EnvironmentSettings() {
  const { org, project, env: current } = Route.useRouteContext();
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
    <SettingsPage
      title={target.name}
      agentChange={{ type: "environments", id: target.id }}
      breadcrumb={[
        {
          label: t("nav.environments"),
          href: `/${org.slug}/${project.slug}/${current.slug}/settings/environments`,
        },
        { label: target.name },
      ]}
      meta={
        <>
          <EnvKind kind={target.kind} />
          <span className="font-mono">{target.slug}</span>
          <span className="font-mono">{target.id}</span>
        </>
      }
    >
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
            <Behaviour env={e} admin={admin} />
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
      <ConfirmDialog
        open={pending !== null}
        onOpenChange={(o) => !o && setPending(null)}
        title={t("settings.retention_confirm_title")}
        description={t("settings.retention_confirm_body", {
          days: String(pending?.retention_days ?? ""),
        })}
        confirmLabel={t("common.save")}
        onConfirm={() => {
          if (pending) run(pending);
          setPending(null);
        }}
      />
    </>
  );
}

/** The behaviour switches (environments.update `behaviour`): the kind's defaults until set here. */
function Behaviour({ env, admin }: { env: Schemas["EnvironmentDetail"]; admin: boolean }) {
  const save = useSave("environments.update");
  return (
    <Section title={t("settings.behaviour")}>
      <SettingsForm
        key={`${env.kind}:${JSON.stringify(env.behaviour)}`}
        value={env.behaviour ?? {}}
        fields={envSwitchFields()}
        disabled={!admin}
        pending={save.isPending}
        onSave={(c) => save.mutate({ env_id: env.id, behaviour: c })}
      />
    </Section>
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
    <Section title={t("settings.protection")} variant="flush">
      <fieldset className="flex flex-col divide-y">
        <legend className="sr-only">{t("settings.protection")}</legend>
        {GATES.map((g) => (
          <Label key={g} className="flex items-center gap-3 px-4 py-3 font-normal">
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
        <div className="flex min-h-12 items-center justify-end gap-2 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          {(env.require_approval ?? []).some((g) => !gates.includes(g)) ? (
            <ConfirmButton
              size="default"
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
            <Label className="flex items-center gap-3 font-normal">
              <Switch
                checked={!!d.require_verified_identity}
                disabled={!can(project, "projects:admin") || update.isPending}
                onCheckedChange={(c) =>
                  update.mutate({ env_id: envId, require_verified_identity: c })
                }
              />
              {t("settings.require_verified")}
            </Label>
            <ul aria-label={t("settings.identity_keys")} className="divide-y rounded-xl border">
              {(d.secrets ?? []).map((sec, i) => (
                <li key={sec.kid} className="flex items-center justify-between gap-3 px-3 py-2.5">
                  <span className="flex min-w-0 items-center gap-2">
                    <span className="truncate font-mono text-mono">{sec.kid}</span>
                    {i === 0 && <Status status="active" label={t("settings.status_active")} />}
                  </span>
                  <Ago at={sec.created_at} className="shrink-0 text-meta text-muted-foreground" />
                </li>
              ))}
            </ul>
          </div>
        )}
      </Loaded>
    </Section>
  );
}
