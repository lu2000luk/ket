// `/:org/settings/members` (08 §2.5 Org): members with their org role and project roles (members.list). Invites,
// role changes and custom roles wait for their Ops (track F).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Loaded, Section, SettingsPage, when } from "@/components/settings/kit";
import { PersonAvatar } from "@/components/ui/avatar";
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
import { roleLabel, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/settings/members")({ component: Members });

function Members() {
  const { org } = Route.useRouteContext();
  const q = useOpQuery<Schemas["MembersListOutput"]>("members.list", {
    org_id: org.id,
    limit: 200,
  });
  const projects = new Map(org.projects.map((p) => [p.id, p.name]));
  return (
    <SettingsPage title={t("settings.members")} description={t("settings.members_body")}>
      <Section title={t("settings.members")}>
        <Loaded q={q}>
          {(d) => (
            <Table aria-label={t("settings.members")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("settings.member")}</TableHead>
                  <TableHead>{t("settings.org_role")}</TableHead>
                  <TableHead>{t("settings.project_roles")}</TableHead>
                  <TableHead>{t("settings.created")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {(d.members ?? []).map((m) => (
                  <TableRow key={m.id}>
                    <TableCell className="max-w-72">
                      <span className="flex min-w-0 items-center gap-2" title={m.name ?? m.email}>
                        <PersonAvatar name={m.name} email={m.email} id={m.id} size={20} />
                        <span className="truncate">{m.name ?? m.email}</span>
                      </span>
                      <span className="text-muted-foreground text-xs" title={m.email}>
                        {m.email}
                      </span>
                      {m.disabled && (
                        <Badge variant="outline" className="ms-2">
                          {t("settings.disabled")}
                        </Badge>
                      )}
                    </TableCell>
                    <TableCell>{m.role ? roleLabel(m.role) : "—"}</TableCell>
                    <TableCell className="text-xs">
                      {(m.grants ?? []).length === 0
                        ? "—"
                        : (m.grants ?? [])
                            .map(
                              (g) =>
                                `${projects.get(g.project_id ?? "") ?? g.project_id}: ${roleLabel(g.role ?? "")}`,
                            )
                            .join(", ")}
                    </TableCell>
                    <TableCell>{when(m.created_at)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
