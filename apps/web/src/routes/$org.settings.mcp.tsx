// `/:org/settings/mcp` (08 §2.5 Org, 07 §4.7, §4.10, #109): connected MCP apps (OAuth grants) with revoke, the
// changes MCP clients asked for that wait for a human, and the org's confirmation mode and client host allowlist.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link } from "@tanstack/react-router";
import { PlugZap } from "lucide-react";
import {
  ConfirmButton,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
  StatusBadge,
} from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import type { Grant, Proposal } from "@/lib/mcp";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/settings/mcp")({ component: OrgMCP });

function OrgMCP() {
  const { org } = Route.useRouteContext();
  const admin = can(org, "mcp:admin");
  return (
    <SettingsPage title={t("mcp.title")} description={t("mcp.description")}>
      <ConnectedApps orgId={org.id} admin={admin} />
      <Pending orgId={org.id} />
      <McpSettings orgId={org.id} canRead={can(org, "mcp:read")} canWrite={admin} />
    </SettingsPage>
  );
}

const ago = (iso: string | null | undefined) =>
  iso ? (
    <time dateTime={iso} title={formatDateTime(iso)}>
      {formatAgo(iso)}
    </time>
  ) : (
    "—"
  );

function access(g: Grant) {
  const r = g.restrictions;
  const where = r.env_ids.length
    ? t("mcp.restricted_envs", { n: r.env_ids.length })
    : r.project_ids.length
      ? t("mcp.restricted_projects", { n: r.project_ids.length })
      : t("mcp.everywhere");
  return [t("mcp.scopes_n", { n: g.scopes.length }), where, r.read_only ? t("mcp.read_only") : null]
    .filter(Boolean)
    .join(" · ");
}

function ConnectedApps({ orgId, admin }: { orgId: string; admin: boolean }) {
  const input = { org_id: orgId, ...(admin ? { all: true } : {}) };
  const q = useOpQuery<{ grants: Grant[] }>("oauth_grants.list", input);
  const revoke = useOpMutation<Grant>("oauth_grants.revoke", {
    onSuccess: () => toast.success(t("mcp.revoked")),
    onError: (e) => toast.error(e),
  });
  return (
    <Section
      title={t("mcp.apps")}
      description={admin ? `${t("mcp.apps_body")} ${t("mcp.apps_all")}` : t("mcp.apps_body")}
    >
      <Loaded q={q}>
        {(d) =>
          d.grants.length === 0 ? (
            <Empty>
              <EmptyHeader>
                <EmptyMedia variant="icon">
                  <PlugZap aria-hidden />
                </EmptyMedia>
                <EmptyTitle>{t("mcp.apps_empty")}</EmptyTitle>
                <EmptyDescription>
                  {t("mcp.apps_empty_body", { url: `${window.location.origin}/mcp` })}
                </EmptyDescription>
              </EmptyHeader>
            </Empty>
          ) : (
            <div className="overflow-x-auto">
              <Table aria-label={t("mcp.apps")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("mcp.col_app")}</TableHead>
                    {admin && <TableHead>{t("mcp.col_member")}</TableHead>}
                    <TableHead>{t("mcp.col_access")}</TableHead>
                    <TableHead>{t("mcp.col_last_used")}</TableHead>
                    <TableHead>
                      <span className="sr-only">{t("mcp.revoke")}</span>
                    </TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {d.grants.map((g) => (
                    <TableRow key={g.id}>
                      <TableCell className="max-w-64">
                        <div className="flex min-w-0 flex-col">
                          <span className="truncate font-medium" title={g.client.name}>
                            {g.client.name}
                          </span>
                          <span
                            className="truncate font-mono text-muted-foreground text-xs"
                            title={g.client.host ?? undefined}
                          >
                            {g.client.host ?? g.client.client_id}
                          </span>
                        </div>
                      </TableCell>
                      {admin && <TableCell className="font-mono text-xs">{g.member_id}</TableCell>}
                      <TableCell className="text-sm">{access(g)}</TableCell>
                      <TableCell className="text-sm tabular-nums">{ago(g.last_used_at)}</TableCell>
                      <TableCell className="text-right">
                        <ConfirmButton
                          label={t("mcp.revoke")}
                          ariaLabel={`${t("mcp.revoke")} ${g.client.name}`}
                          title={t("mcp.revoke_title", { name: g.client.name })}
                          description={t("mcp.revoke_body")}
                          confirmLabel={t("mcp.revoke")}
                          pending={revoke.isPending && revoke.variables?.id === g.id}
                          onConfirm={() => revoke.mutate({ org_id: orgId, id: g.id })}
                        />
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </div>
          )
        }
      </Loaded>
    </Section>
  );
}

function Pending({ orgId }: { orgId: string }) {
  const q = useOpQuery<{ proposals: Proposal[] }>("proposals.list", {
    org_id: orgId,
    status: "pending",
  });
  return (
    <Section title={t("mcp.pending")} description={t("mcp.pending_body")}>
      <Loaded q={q}>
        {(d) =>
          d.proposals.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("mcp.pending_empty")}</p>
          ) : (
            <ul className="flex flex-col divide-y rounded-lg border">
              {d.proposals.map((p) => (
                <li key={p.id} className="flex flex-wrap items-center gap-3 px-3 py-2">
                  <span className="min-w-0 flex-1 truncate font-mono text-xs" title={p.op}>
                    {p.op}
                  </span>
                  <Badge variant="outline">{p.risk}</Badge>
                  <StatusBadge status={p.status} />
                  <span className="text-muted-foreground text-xs tabular-nums">
                    {ago(p.created_at)}
                  </span>
                  <Button
                    size="sm"
                    variant="outline"
                    render={
                      <Link
                        to="/approve/$proposalId"
                        params={{ proposalId: p.id }}
                        search={{ org: orgId }}
                      />
                    }
                  >
                    {t("mcp.open")}
                  </Button>
                </li>
              ))}
            </ul>
          )
        }
      </Loaded>
    </Section>
  );
}

function McpSettings({
  orgId,
  canRead,
  canWrite,
}: {
  orgId: string;
  canRead: boolean;
  canWrite: boolean;
}) {
  const q = useOpQuery<Schemas["MCPSettings"]>(
    "mcp_settings.get",
    { org_id: orgId },
    { enabled: canRead },
  );
  if (!canRead) return null;
  return (
    <Section title={t("mcp.settings")} description={t("mcp.settings_body")}>
      <Loaded q={q}>
        {(s) => (
          <OpSettings
            value={s as Record<string, unknown>}
            update="mcp_settings.update"
            input={{ org_id: orgId }}
            canWrite={canWrite}
            fields={[
              {
                name: "confirmation",
                label: t("mcp.confirmation"),
                kind: "select",
                options: [
                  { value: "standard", label: t("mcp.confirmation_standard") },
                  { value: "strict", label: t("mcp.confirmation_strict") },
                ],
              },
              {
                name: "allowed_client_hosts",
                label: t("mcp.hosts"),
                kind: "lines",
                help: t("mcp.hosts_help"),
              },
            ]}
          />
        )}
      </Loaded>
    </Section>
  );
}
