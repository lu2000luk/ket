// `/compliance/encryption` (08 §2.5, 06 §5.8): the environment's object data keys and the sealed kinds
// (env_data_keys.list, rotate), and for instance admins the vault key status (vault.status) with the re-wrap job
// (vault.rewrap). Key ids and dates only: no key bytes ever reach the dashboard.
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { StateBadge } from "@/components/compliance/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Panel } from "@/components/page";
import {
  Ago,
  ConfirmButton,
  Facts,
  Loaded,
  Section,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/encryption")({
  head: () => ({ meta: [{ title: `${t("nav.encryption")} · Ket` }] }),
  component: EncryptionPage,
});

type DataKey = NonNullable<Schemas["EnvDataKeysListOutput"]["keys"]>[number];
type Kid = NonNullable<Schemas["VaultStatusOutput"]["kids"]>[number];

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
  const columns: Column<DataKey>[] = [
    {
      id: "kid",
      header: t("encryption.kid"),
      cell: (k) => <span className="font-mono font-normal text-mono">{k.kid}</span>,
    },
    { id: "state", header: t("encryption.state"), cell: (k) => <StateBadge state={k.state} /> },
    {
      id: "wrap",
      header: t("encryption.wrap_kid"),
      cell: (k) => <span className="font-mono text-mono">{k.wrap_kid ?? "—"}</span>,
    },
    { id: "created", header: t("encryption.created"), cell: (k) => <Ago at={k.created_at} /> },
    { id: "updated", header: t("encryption.updated"), cell: (k) => <Ago at={k.updated_at} /> },
  ];
  return (
    <SettingsPage
      wide
      title={t("nav.encryption")}
      description={t("encryption.body")}
      actions={
        can(project, "compliance:admin") && (
          <ConfirmButton
            size="default"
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
      <Section
        variant="bare"
        title={t("encryption.data_keys")}
        description={t("encryption.data_keys_body")}
      >
        <Loaded q={keys}>
          {(d) => (
            <div className="flex flex-col gap-3">
              <Panel className="flex flex-wrap items-center gap-2 px-4 py-3">
                <span className="me-2 text-meta text-muted-foreground">
                  {t("encryption.kinds")}
                </span>
                {(d.encrypted_kinds ?? []).length === 0 ? (
                  <span className="text-body text-muted-foreground">
                    {t("encryption.kinds_none")}
                  </span>
                ) : (
                  (d.encrypted_kinds ?? []).map((k) => (
                    <Badge key={k} variant="outline" className="font-mono">
                      {k}
                    </Badge>
                  ))
                )}
              </Panel>
              <DataGrid
                label={t("encryption.data_keys")}
                columns={columns}
                rows={d.keys ?? []}
                rowKey={(k) => k.kid ?? ""}
                controls={false}
                empty={
                  <p className="px-3 py-6 text-center text-muted-foreground">
                    {t("encryption.no_keys")}
                  </p>
                }
              />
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
  const columns: Column<Kid>[] = [
    {
      id: "kid",
      header: t("encryption.kid"),
      cell: (k) => (
        <span className="flex items-center gap-2">
          <span className="font-mono font-normal text-mono">{k.kid}</span>
          {k.current && <StatusBadge status="active" label={t("encryption.current")} />}
        </span>
      ),
    },
    {
      id: "values",
      header: t("encryption.values"),
      numeric: true,
      cell: (k) => formatNumber(k.values ?? 0),
    },
    {
      id: "known",
      header: t("encryption.known"),
      cell: (k) =>
        k.known ? (
          t("compliance.yes")
        ) : (
          <StatusBadge tone="error" label={t("encryption.unknown_kid")} />
        ),
    },
  ];
  return (
    <Section
      variant="bare"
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
          <div className="flex flex-col gap-3">
            <KpiStrip label={t("encryption.vault")}>
              <KpiCard
                delta={false}
                label={t("encryption.rewrap_pending")}
                value={v.rewrap_pending ?? 0}
              />
              <KpiCard delta={false} label={t("encryption.unsealed")} value={v.unsealed ?? 0} />
              <KpiCard
                delta={false}
                label={t("encryption.unreadable")}
                value={v.unreadable ?? 0}
                footer={
                  (v.unreadable ?? 0) > 0 && (
                    <span className="text-destructive-foreground text-meta">
                      {t("encryption.unreadable_hint")}
                    </span>
                  )
                }
              />
            </KpiStrip>
            <Panel className="p-4">
              <Facts
                items={[
                  [
                    t("encryption.backend"),
                    v.backend ?? (
                      <StatusBadge key="b" tone="error" label={t("encryption.no_backend")} />
                    ),
                  ],
                  [t("encryption.active_kid"), v.active_kid, true],
                  ...(v.kms
                    ? [
                        [t("encryption.kms"), `${v.kms.provider} · ${v.kms.key}`, true] as [
                          string,
                          string,
                          boolean,
                        ],
                      ]
                    : []),
                  [t("encryption.keyring"), (v.keyring ?? []).join(", ") || null, true],
                ]}
              />
            </Panel>
            {(v.kids ?? []).length > 0 && (
              <DataGrid
                label={t("encryption.kids")}
                columns={columns}
                rows={v.kids ?? []}
                rowKey={(k) => k.kid ?? ""}
                controls={false}
              />
            )}
          </div>
        )}
      </Loaded>
    </Section>
  );
}
