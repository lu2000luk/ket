// `/:org/settings/sso` (08 §2.5 Org, §9.3, #126): the org's OpenID Connect connections (create, edit, test,
// enforce, delete) and its verified email domains (TXT record, verify, remove).
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { BadgeCheck, Globe, LockKeyhole, Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  Ago,
  ConfirmButton,
  Facts,
  type FieldSpec,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CopyValue } from "@/components/ui/copy-value";
import { Input } from "@/components/ui/input";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/settings/sso")({ component: OrgSSO });

type Connection = Schemas["SSOConnection"];
type Domain = Schemas["VerifiedDomain"];

const ROLES = ["admin", "member", "viewer"] as const;

function connectionFields(isNew: boolean): FieldSpec[] {
  return [
    { name: "name", label: t("sso.name"), kind: "text", placeholder: "Okta" },
    {
      name: "issuer",
      label: t("sso.issuer"),
      kind: "text",
      required: true,
      wide: true,
      placeholder: "https://acme.okta.com",
    },
    { name: "client_id", label: t("sso.client_id"), kind: "text", required: true },
    {
      name: "client_secret",
      label: t("sso.client_secret"),
      kind: "secret",
      // a new connection has no stored secret to keep
      placeholder: isNew ? "" : undefined,
    },
    { name: "jit_enabled", label: t("sso.jit"), kind: "bool" },
    {
      name: "default_role",
      label: t("sso.default_role"),
      kind: "select",
      options: ROLES.map((r) => ({ value: r, label: t(`role.${r}`) })),
    },
    { name: "enforced", label: t("sso.enforce"), kind: "bool", help: t("sso.enforce_help") },
    ...(isNew
      ? []
      : [{ name: "enabled", label: t("sso.enabled_field"), kind: "bool" } as FieldSpec]),
    {
      name: "allowed_domains",
      label: t("sso.allowed_domains"),
      kind: "lines",
      help: t("sso.allowed_domains_help"),
      optional: true,
    },
    { name: "require_email_verified", label: t("sso.require_verified"), kind: "bool" },
    {
      name: "role_map",
      label: t("sso.role_map"),
      kind: "json",
      help: t("sso.role_map_help"),
      optional: true,
    },
    { name: "scopes", label: t("sso.scopes"), kind: "text", optional: true },
    {
      name: "token_auth",
      label: t("sso.token_auth"),
      kind: "select",
      options: [
        { value: "client_secret_basic", label: "client_secret_basic" },
        { value: "client_secret_post", label: "client_secret_post" },
      ],
      optional: true,
    },
    { name: "email_claim", label: t("sso.email_claim"), kind: "text", optional: true },
    { name: "name_claim", label: t("sso.name_claim"), kind: "text", optional: true },
    { name: "groups_claim", label: t("sso.groups_claim"), kind: "text", optional: true },
  ];
}

const NEW_DEFAULTS = {
  jit_enabled: true,
  default_role: "member",
  enforced: false,
  require_email_verified: true,
};

function OrgSSO() {
  const { org } = Route.useRouteContext();
  const admin = can(org, "members:admin");
  // the connection in the sheet: "new", or an id
  const [open, setOpen] = useState<string | null>(null);
  return (
    <SettingsPage
      title={t("sso.title")}
      actions={
        admin && (
          <Button onClick={() => setOpen("new")}>
            <Plus aria-hidden />
            {t("sso.new")}
          </Button>
        )
      }
    >
      <Connections orgId={org.id} admin={admin} open={open} setOpen={setOpen} />
      <Domains orgId={org.id} admin={admin} />
    </SettingsPage>
  );
}

function Connections({
  orgId,
  admin,
  open,
  setOpen,
}: {
  orgId: string;
  admin: boolean;
  open: string | null;
  setOpen: (v: string | null) => void;
}) {
  const qc = useQueryClient();
  const q = useOpQuery<{ connections: Connection[] }>("sso_connections.list", {
    org_id: orgId,
    limit: 100,
  });
  const rows = q.data?.connections ?? [];
  const current = open && open !== "new" ? rows.find((c) => c.id === open) : undefined;
  const create = useSave<Connection>(
    "sso_connections.create",
    (c) => {
      // the sheet stays open on the new connection: its redirect URI goes to the IdP next
      setOpen(c.id ?? null);
      void qc.refetchQueries({ queryKey: ["instance"] });
    },
    t("sso.created"),
  );
  const update = useSave<Connection>("sso_connections.update", undefined, t("sso.saved"));
  const remove = useSave("sso_connections.delete", () => setOpen(null), t("sso.deleted"));
  const test = useSave<Schemas["SSOConnectionsTestOutput"]>(
    "sso_connections.test",
    (r) => (r.ok ? toast.success(t("sso.test_ok")) : toast.error(new Error(r.error ?? ""))),
    null,
  );

  const columns: Column<Connection>[] = [
    {
      id: "name",
      header: t("sso.col_name"),
      cell: (c) => <span className="truncate font-medium">{c.name}</span>,
    },
    {
      id: "issuer",
      header: t("sso.col_issuer"),
      cell: (c) => <span className="truncate font-mono text-mono">{c.issuer}</span>,
      className: "max-lg:hidden",
    },
    {
      id: "status",
      header: t("sso.col_status"),
      cell: (c) => (
        // one lifecycle badge per row: an enforced connection is enabled too
        <StatusBadge
          status={c.enabled ? "enabled" : "disabled"}
          label={c.enabled ? t(c.enforced ? "sso.enforced" : "sso.enabled") : t("sso.disabled")}
        />
      ),
    },
    {
      id: "last_login",
      header: t("sso.col_last_login"),
      cell: (c) => <Ago at={c.last_login_at} />,
    },
  ];

  return (
    <Section variant="bare" title={t("sso.connections")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="sso-connections"
          label={t("sso.connections")}
          columns={columns}
          rows={q.data?.connections}
          loading={q.isPending}
          rowKey={(c) => c.id ?? ""}
          controls={false}
          onOpen={(c) => setOpen(c.id ?? null)}
          empty={<EmptyState icon={<LockKeyhole aria-hidden />} title={t("sso.empty")} />}
        />
      )}
      <Sheet open={open != null} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup className="[--sheet-w:40rem]">
          <SheetHeader>
            <SheetTitle>{current ? current.name : t("sso.new")}</SheetTitle>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            {/* registered at the IdP before it hands out the client ID asked for below */}
            {open === "new" && (
              <Facts
                items={[
                  [t("sso.redirect_uri"), `${window.location.origin}/oauth/oidc/callback`, true],
                ]}
              />
            )}
            {current && (
              <>
                <Facts
                  items={[
                    [t("sso.redirect_uri"), current.redirect_uri, true],
                    [
                      t("sso.sign_in_url"),
                      `${window.location.origin}/sso/${signInSlug(current)}`,
                      true,
                    ],
                  ]}
                />
                {admin && (
                  <div className="flex flex-wrap gap-2">
                    <Button
                      size="sm"
                      variant="outline"
                      loading={test.isPending}
                      onClick={() => test.mutate({ org_id: orgId, id: current.id })}
                    >
                      {t("sso.test")}
                    </Button>
                    <ConfirmButton
                      label={t("sso.delete")}
                      title={t("sso.delete_title", { name: current.name ?? "" })}
                      description={t("sso.delete_body")}
                      confirmLabel={t("sso.delete")}
                      pending={remove.isPending}
                      onConfirm={() => remove.mutate({ org_id: orgId, id: current.id })}
                    />
                  </div>
                )}
              </>
            )}
            {(open === "new" || current) && (
              <SettingsForm
                key={current ? JSON.stringify(current) : "new"}
                layout="plain"
                value={(current ?? NEW_DEFAULTS) as Record<string, unknown>}
                fields={connectionFields(!current)}
                disabled={!admin}
                saveLabel={current ? t("sso.save") : t("sso.create")}
                pending={current ? update.isPending : create.isPending}
                onSave={(changes) =>
                  current
                    ? update.mutate({ org_id: orgId, id: current.id, ...changes })
                    : create.mutate({ org_id: orgId, ...changes })
                }
              />
            )}
          </SheetBody>
        </SheetPopup>
      </Sheet>
    </Section>
  );
}

/** The org slug of a connection's sign-in path (`/api/v1/session/sso/<slug>`). */
const signInSlug = (c: Connection) => c.sign_in_path?.split("/").pop() ?? "";

function Domains({ orgId, admin }: { orgId: string; admin: boolean }) {
  const q = useOpQuery<{ domains: Domain[] }>("verified_domains.list", { org_id: orgId });
  const [domain, setDomain] = useState("");
  const add = useSave<Domain>("verified_domains.create", () => setDomain(""), null);
  const verify = useSave<Domain>(
    "verified_domains.verify",
    (d) =>
      d.verified
        ? toast.success(t("domains.verified_toast"))
        : toast.error(new Error(t("domains.not_found"))),
    null,
  );
  const remove = useSave("verified_domains.delete", undefined, null);

  function submit(e: FormEvent) {
    e.preventDefault();
    if (domain.trim()) add.mutate({ org_id: orgId, domain: domain.trim() });
  }

  const columns: Column<Domain>[] = [
    {
      id: "domain",
      header: t("domains.domain"),
      cell: (d) => <span className="truncate font-medium">{d.domain}</span>,
    },
    {
      id: "status",
      header: t("domains.status"),
      cell: (d) => (
        <StatusBadge
          status={d.verified ? "success" : "pending"}
          label={d.verified ? t("domains.verified") : t("domains.pending")}
        />
      ),
    },
    {
      id: "txt",
      header: t("domains.txt"),
      title: () => t("domains.txt_help"),
      cell: (d) => <CopyValue value={d.txt_record ?? ""} label={t("domains.txt")} />,
    },
    {
      id: "checked",
      header: t("domains.checked_col"),
      cell: (d) => <Ago at={d.checked_at} />,
      className: "max-lg:hidden",
    },
    ...(admin
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("security.actions")}</span>,
            label: t("security.actions"),
            hideable: false,
            sticky: true,
            className: "w-48 text-end",
            cell: (d: Domain) => (
              <span className="flex justify-end gap-2">
                {!d.verified && (
                  <Button
                    size="sm"
                    variant="outline"
                    loading={verify.isPending && verify.variables?.id === d.id}
                    onClick={() => verify.mutate({ org_id: orgId, id: d.id })}
                  >
                    {t("domains.verify")}
                  </Button>
                )}
              </span>
            ),
          } satisfies Column<Domain>,
        ]
      : []),
  ];

  return (
    <Section
      variant="bare"
      title={t("domains.title")}
      actions={
        admin && (
          <form className="flex items-center gap-2" onSubmit={submit}>
            <Input
              aria-label={t("domains.domain")}
              placeholder="acme.com"
              value={domain}
              onChange={(e) => setDomain(e.target.value)}
              className="w-48"
            />
            <Button type="submit" variant="outline" loading={add.isPending}>
              {t("domains.add")}
            </Button>
          </form>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="sso-domains"
          label={t("domains.title")}
          columns={columns}
          rows={q.data?.domains}
          loading={q.isPending}
          rowKey={(d) => d.id ?? ""}
          rowActions={
            admin
              ? (d) => [
                  !d.verified && {
                    id: "verify",
                    label: t("domains.verify"),
                    icon: <BadgeCheck aria-hidden />,
                    onSelect: () => verify.mutate({ org_id: orgId, id: d.id }),
                  },
                  {
                    id: "remove",
                    label: t("domains.remove"),
                    icon: <Trash2 aria-hidden />,
                    destructive: true,
                    confirm: {
                      title: t("domains.remove_title", { domain: d.domain ?? "" }),
                      description: t("domains.remove_body"),
                    },
                    onSelect: () => remove.mutateAsync({ org_id: orgId, id: d.id }),
                  },
                ]
              : undefined
          }
          controls={false}
          empty={<EmptyState icon={<Globe aria-hidden />} title={t("domains.empty")} />}
        />
      )}
    </Section>
  );
}
