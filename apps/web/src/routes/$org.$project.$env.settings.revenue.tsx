// `/settings/revenue` (E): reporting currency and FX table (revenue_settings), revenue sources (Stripe, App Store,
// Google Play: create, edit, rotate credentials, backfill, delete) and the customer → app user map.

import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { History, Pencil, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { KindLabel, kindOptions } from "@/components/kind-label";
import {
  type FieldSpec,
  JsonView,
  Loaded,
  OpSettings,
  Section,
  SettingsForm,
  SettingsPage,
  StatusBadge,
  useSave,
  when,
} from "@/components/settings/kit";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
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
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/revenue")({
  component: RevenueSettings,
});

type Source = Schemas["RevenueSource"];

const sourceFields = (create: boolean): FieldSpec[] => [
  { name: "name", label: t("settings.name"), kind: "text", required: create },
  ...(create
    ? [
        {
          name: "provider",
          label: t("settings.provider"),
          kind: "select" as const,
          options: kindOptions("revenue"),
        },
      ]
    : []),
  { name: "description", label: t("settings.description"), kind: "text" },
  { name: "enabled", label: t("settings.enabled"), kind: "bool" },
  {
    name: "secret",
    label: t("settings.signing_secret"),
    kind: "secret",
    help: t("settings.rev_secret_help"),
  },
  {
    name: "api_key",
    label: t("settings.api_key"),
    kind: "secret",
    help: t("settings.rev_api_key_help"),
  },
  {
    name: "credentials",
    label: t("settings.credentials"),
    kind: "secret",
    help: t("settings.rev_credentials_help"),
  },
  {
    name: "config",
    label: t("settings.config"),
    kind: "json",
    help: t("settings.rev_config_help"),
  },
];

function RevenueSettings() {
  const { project, env } = Route.useRouteContext();
  const settings = useOpQuery<Schemas["RevenueSettings"]>("revenue_settings.get", {
    env_id: env.id,
  });
  return (
    <SettingsPage
      title={t("nav.revenue_settings")}
      agentChange={{ type: "revenue_settings", op: "revenue_settings.*" }}
    >
      {can(project, "config:read") && (
        <Section title={t("settings.currency")}>
          <Loaded q={settings}>
            {(s) => (
              <>
                <OpSettings
                  value={s}
                  update="revenue_settings.update"
                  input={{ env_id: env.id }}
                  canWrite={can(project, "config:write")}
                  fields={[
                    {
                      name: "reporting_currency",
                      label: t("settings.reporting_currency"),
                      kind: "text",
                      placeholder: "USD",
                    },
                    {
                      name: "fx_rates",
                      label: t("settings.fx_rates"),
                      kind: "json",
                      help: t("settings.fx_rates_help"),
                    },
                  ]}
                />
                <Disclosure className="mt-4" title={t("settings.default_rates")}>
                  <JsonView label={t("settings.default_rates")} value={s.default_rates ?? {}} />
                </Disclosure>
              </>
            )}
          </Loaded>
        </Section>
      )}
      {can(project, "pipelines:read") && (
        <Sources envId={env.id} write={can(project, "pipelines:write")} />
      )}
      {can(project, "users:read") && (
        <Customers envId={env.id} write={can(project, "users:write")} />
      )}
    </SettingsPage>
  );
}

function Sources({ envId, write }: { envId: string; write: boolean }) {
  const q = useOpQuery<Schemas["RevenueSourcesListOutput"]>("revenue_sources.list", {
    env_id: envId,
  });
  const [editing, setEditing] = useState<Source | "new" | null>(null);
  const create = useSave("revenue_sources.create", () => setEditing(null));
  const update = useSave("revenue_sources.update", () => setEditing(null));
  const backfill = useSave("revenue_sources.backfill", undefined, t("settings.queued"));
  const remove = useSave("revenue_sources.delete");
  return (
    <Section
      title={t("settings.revenue_sources")}
      description={t("settings.revenue_sources_body")}
      actions={
        write && (
          <Button onClick={() => setEditing("new")}>
            <Plus aria-hidden />
            {t("settings.add_source")}
          </Button>
        )
      }
    >
      <Loaded q={q}>
        {(d) =>
          (d.sources ?? []).length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("settings.no_sources")}</p>
          ) : (
            <Table aria-label={t("settings.revenue_sources")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("settings.name")}</TableHead>
                  <TableHead>{t("settings.provider")}</TableHead>
                  <TableHead>{t("settings.webhook_url")}</TableHead>
                  <TableHead>{t("settings.backfill")}</TableHead>
                  <TableHead>
                    <span className="sr-only">{t("security.actions")}</span>
                  </TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.sources ?? []).map((s) => (
                  <ActionRow
                    key={s.id}
                    actions={[
                      write && {
                        id: "edit",
                        label: t("settings.edit"),
                        name: t("settings.edit_named", { name: s.name ?? "" }),
                        icon: <Pencil aria-hidden />,
                        onSelect: () => setEditing(s),
                      },
                      write && {
                        id: "backfill",
                        label: t("settings.backfill"),
                        name: t("settings.backfill_named", { name: s.name ?? "" }),
                        icon: <History aria-hidden />,
                        pending: backfill.isPending && backfill.variables?.id === s.id,
                        confirm: {
                          title: t("settings.backfill_title"),
                          description: t("settings.backfill_body"),
                        },
                        onSelect: () => backfill.mutate({ env_id: envId, id: s.id }),
                      },
                      write && {
                        id: "delete",
                        label: t("settings.delete"),
                        name: t("settings.delete_named", { name: s.name ?? "" }),
                        icon: <Trash2 aria-hidden />,
                        destructive: true,
                        confirm: {
                          title: t("settings.delete_title", { name: s.name ?? "" }),
                          description: t("settings.delete_source_body"),
                        },
                        onSelect: () => remove.mutate({ env_id: envId, id: s.id }),
                      },
                    ]}
                    menu={[
                      !!s.url && copyAction("copy-url", t("menu.copy_url"), s.url),
                      copyAction("copy-id", t("menu.copy_id"), s.id ?? ""),
                    ]}
                  >
                    <TableCell className="max-w-64 break-words">
                      {s.name}
                      {!s.enabled && (
                        <Badge variant="outline" className="ms-2">
                          {t("settings.disabled")}
                        </Badge>
                      )}
                    </TableCell>
                    <TableCell>
                      {s.provider && <KindLabel set="revenue" value={s.provider} />}
                    </TableCell>
                    <TableCell className="max-w-64 truncate font-mono text-xs" title={s.url}>
                      {s.url}
                    </TableCell>
                    <TableCell>
                      <StatusBadge status={s.backfill_status ?? null} />
                      {s.backfill_error && (
                        <span className="ms-2 text-destructive-foreground text-xs">
                          {s.backfill_error}
                        </span>
                      )}
                    </TableCell>
                  </ActionRow>
                ))}
              </TableBody>
            </Table>
          )
        }
      </Loaded>
      <Dialog open={editing !== null} onOpenChange={(o) => !o && setEditing(null)}>
        <DialogPopup className="max-w-2xl">
          <DialogHeader>
            <DialogTitle>
              {editing === "new" ? t("settings.add_source") : t("settings.edit_source")}
            </DialogTitle>
            <DialogDescription>{t("settings.source_dialog_body")}</DialogDescription>
          </DialogHeader>
          {editing === "new" ? (
            <SettingsForm
              dialog
              value={{ provider: "stripe", enabled: true }}
              fields={sourceFields(true)}
              pending={create.isPending}
              saveLabel={t("settings.create")}
              onSave={(c) =>
                create.mutate({ env_id: envId, provider: "stripe", enabled: true, ...c })
              }
            />
          ) : (
            editing && (
              <SettingsForm
                dialog
                value={editing}
                fields={sourceFields(false)}
                pending={update.isPending}
                onSave={(c) => update.mutate({ env_id: envId, id: editing.id, ...c })}
              />
            )
          )}
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function Customers({ envId, write }: { envId: string; write: boolean }) {
  const sources = useOpQuery<Schemas["RevenueSourcesListOutput"]>("revenue_sources.list", {
    env_id: envId,
  });
  const list = sources.data?.sources ?? [];
  const [picked, setPicked] = useState<string | null>(null);
  const sourceId = picked ?? list[0]?.id ?? null;
  const q = useOpQuery<Schemas["RevenueCustomersListOutput"]>(
    "revenue_customers.list",
    { env_id: envId, source_id: sourceId, limit: 100 },
    { enabled: !!sourceId },
  );
  const map = useSave("revenue_customers.map");
  if (!sourceId) return null;
  return (
    <Section title={t("settings.customers")}>
      <fieldset className="mb-4 flex flex-wrap gap-2">
        <legend className="sr-only">{t("settings.provider")}</legend>
        {list.map((s) => (
          <Button
            key={s.id}
            size="sm"
            variant={s.id === sourceId ? "default" : "outline"}
            aria-pressed={s.id === sourceId}
            onClick={() => setPicked(s.id ?? null)}
          >
            {s.name}
          </Button>
        ))}
      </fieldset>
      {write && (
        <div className="mb-4">
          <SettingsForm
            key={sourceId}
            value={{}}
            saveLabel={t("settings.map_customer")}
            pending={map.isPending}
            fields={[
              {
                name: "customer_id",
                label: t("settings.customer_id"),
                kind: "text",
                required: true,
              },
              {
                name: "app_user_id",
                label: t("settings.app_user_id"),
                kind: "text",
                required: true,
              },
            ]}
            onSave={(c) => map.mutate({ env_id: envId, source_id: sourceId, ...c })}
          />
        </div>
      )}
      <Loaded q={q}>
        {(d) => (
          <Table aria-label={t("settings.customers")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("settings.customer_id")}</TableHead>
                <TableHead>{t("settings.app_user_id")}</TableHead>
                <TableHead>{t("settings.origin")}</TableHead>
                <TableHead>{t("settings.updated")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(d.customers ?? []).map((c) => (
                <ActionRow
                  key={c.customer_id}
                  menu={[
                    copyAction("copy-id", t("settings.copy_customer"), c.customer_id ?? ""),
                    !!c.app_user_id &&
                      copyAction("copy-user", t("settings.copy_user"), c.app_user_id),
                  ]}
                >
                  <TableCell className="font-mono">{c.customer_id}</TableCell>
                  <TableCell className="font-mono">{c.app_user_id ?? "—"}</TableCell>
                  <TableCell>{c.origin ?? "—"}</TableCell>
                  <TableCell>{when(c.updated_at)}</TableCell>
                </ActionRow>
              ))}
            </TableBody>
          </Table>
        )}
      </Loaded>
    </Section>
  );
}
