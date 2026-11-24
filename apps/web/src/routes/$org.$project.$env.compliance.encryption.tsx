// `/compliance/encryption` (08 §2.5, 06 §5.8): the environment's object data keys and the sealed kinds
// (env_data_keys.list, rotate), and for instance admins the vault key status (vault.status) with the re-wrap job
// (vault.rewrap). Key ids and dates only: no key bytes ever reach the dashboard.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { StateBadge } from "@/components/compliance/parts";
import {
  ConfirmButton,
  Loaded,
  Section,
  SettingsPage,
  useSave,
  when,
} from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/encryption")({
  head: () => ({ meta: [{ title: `${t("nav.encryption")} · Ket` }] }),
  component: EncryptionPage,
});

function EncryptionPage() {
  const { org, project, env } = Route.useRouteContext();
  const keys = useOpQuery<Schemas["EnvDataKeysListOutput"]>("env_data_keys.list", {
    env_id: env.id,
  });
  const rotate = useSave<Schemas["EnvDataKeysRotateOutput"]>(
    "env_data_keys.rotate",
    undefined,
    t("encryption.rotated"),
  );
  return (
    <SettingsPage title={t("nav.encryption")} description={t("encryption.body")}>
      <Section
        title={t("encryption.data_keys")}
        description={t("encryption.data_keys_body")}
        actions={
          can(project, "compliance:admin") && (
            <ConfirmButton
              label={t("encryption.rotate")}
              title={t("encryption.rotate_title")}
              description={t("encryption.rotate_body")}
              variant="outline"
              pending={rotate.isPending}
              onConfirm={() => rotate.mutate({ env_id: env.id })}
            />
          )
        }
      >
        <Loaded q={keys}>
          {(d) => (
            <div className="flex flex-col gap-4">
              <div>
                <p className="mb-2 font-medium text-sm">{t("encryption.kinds")}</p>
                <div className="flex flex-wrap gap-1">
                  {(d.encrypted_kinds ?? []).length === 0 ? (
                    <span className="text-muted-foreground text-sm">
                      {t("encryption.kinds_none")}
                    </span>
                  ) : (
                    (d.encrypted_kinds ?? []).map((k) => (
                      <Badge key={k} variant="outline">
                        {k}
                      </Badge>
                    ))
                  )}
                </div>
              </div>
              {(d.keys ?? []).length === 0 ? (
                <p className="text-muted-foreground text-sm">{t("encryption.no_keys")}</p>
              ) : (
                <Table aria-label={t("encryption.data_keys")}>
                  <TableHeader>
                    <TableRow>
                      <TableHead>{t("encryption.kid")}</TableHead>
                      <TableHead>{t("encryption.state")}</TableHead>
                      <TableHead>{t("encryption.wrap_kid")}</TableHead>
                      <TableHead>{t("encryption.created")}</TableHead>
                      <TableHead>{t("encryption.updated")}</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {(d.keys ?? []).map((k) => (
                      <TableRow key={k.kid}>
                        <TableCell className="font-mono text-xs">{k.kid}</TableCell>
                        <TableCell>
                          <StateBadge state={k.state} />
                        </TableCell>
                        <TableCell className="font-mono text-xs">{k.wrap_kid ?? "—"}</TableCell>
                        <TableCell className="whitespace-nowrap text-xs">
                          {when(k.created_at)}
                        </TableCell>
                        <TableCell className="whitespace-nowrap text-xs">
                          {when(k.updated_at)}
                        </TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              )}
            </div>
          )}
        </Loaded>
      </Section>
      {can(org, "instance:admin") && <Vault />}
    </SettingsPage>
  );
}

function Vault() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["VaultStatusOutput"]>("vault.status", { org_id: org.id });
  const rewrap = useSave<Schemas["VaultRewrapOutput"]>(
    "vault.rewrap",
    undefined,
    t("encryption.rewrap_queued"),
  );
  return (
    <Section
      title={t("encryption.vault")}
      description={t("encryption.vault_body")}
      actions={
        <ConfirmButton
          label={t("encryption.rewrap")}
          title={t("encryption.rewrap_title")}
          description={t("encryption.rewrap_body")}
          variant="outline"
          pending={rewrap.isPending}
          onConfirm={() => rewrap.mutate({ org_id: org.id })}
        />
      }
    >
      <Loaded q={q}>
        {(v) => (
          <div className="flex flex-col gap-4">
            <dl className="grid grid-cols-[minmax(9rem,auto)_1fr] gap-x-4 gap-y-2 text-sm">
              <dt className="text-muted-foreground">{t("encryption.backend")}</dt>
              <dd>{v.backend ?? <Badge variant="error">{t("encryption.no_backend")}</Badge>}</dd>
              <dt className="text-muted-foreground">{t("encryption.active_kid")}</dt>
              <dd className="font-mono text-xs">{v.active_kid ?? "—"}</dd>
              {v.kms && (
                <>
                  <dt className="text-muted-foreground">{t("encryption.kms")}</dt>
                  <dd className="break-all font-mono text-xs">
                    {v.kms.provider} · {v.kms.key}
                  </dd>
                </>
              )}
              <dt className="text-muted-foreground">{t("encryption.keyring")}</dt>
              <dd className="font-mono text-xs">{(v.keyring ?? []).join(", ") || "—"}</dd>
              <dt className="text-muted-foreground">{t("encryption.rewrap_pending")}</dt>
              <dd className="tabular-nums">{formatNumber(v.rewrap_pending ?? 0)}</dd>
              <dt className="text-muted-foreground">{t("encryption.unsealed")}</dt>
              <dd className="tabular-nums">{formatNumber(v.unsealed ?? 0)}</dd>
              <dt className="text-muted-foreground">{t("encryption.unreadable")}</dt>
              <dd className="tabular-nums">
                {(v.unreadable ?? 0) > 0 ? (
                  <Badge variant="error">{formatNumber(v.unreadable ?? 0)}</Badge>
                ) : (
                  0
                )}
              </dd>
            </dl>
            {(v.kids ?? []).length > 0 && (
              <Table aria-label={t("encryption.kids")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("encryption.kid")}</TableHead>
                    <TableHead>{t("encryption.values")}</TableHead>
                    <TableHead>{t("encryption.current")}</TableHead>
                    <TableHead>{t("encryption.known")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {(v.kids ?? []).map((k) => (
                    <TableRow key={k.kid}>
                      <TableCell className="font-mono text-xs">{k.kid}</TableCell>
                      <TableCell className="tabular-nums">{formatNumber(k.values ?? 0)}</TableCell>
                      <TableCell>{k.current ? t("compliance.yes") : t("compliance.no")}</TableCell>
                      <TableCell>
                        {k.known ? (
                          t("compliance.yes")
                        ) : (
                          <Badge variant="error">{t("compliance.no")}</Badge>
                        )}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )}
          </div>
        )}
      </Loaded>
    </Section>
  );
}
