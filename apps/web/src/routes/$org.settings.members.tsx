// `/:org/settings/members` (08 §2.5 Org): members with their org role and project roles (members.list), role
// changes in a sheet (members.update) and removal (members.remove). Invites need the invite/SMTP backend (OXU-335).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { MoreHorizontal, Search } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlSearch } from "@/components/filter-bar";
import { Ago, ConfirmDialog, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { PersonAvatar } from "@/components/ui/avatar";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, roleLabel, t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/settings/members")({ component: Members });

type Member = Schemas["OrgMember"];
const ORG_ROLES = ["owner", "admin", "member", "viewer"] as const;
const PROJECT_ROLES = ["project_admin", "developer", "analyst", "viewer"] as const;

/** Initials of a name or email, by code point (non-Latin names keep their first letters). */
export const initials = (s: string) =>
  [...s.replace(/@.*/, "").split(/[\s._-]+/)]
    .filter(Boolean)
    .slice(0, 2)
    .map((w) => [...w][0]?.toUpperCase() ?? "")
    .join("");

function Members() {
  const { org, me } = Route.useRouteContext();
  const { search, set } = useUrlSearch();
  const text = typeof search.q === "string" ? search.q : "";
  const role = typeof search.role === "string" ? search.role : undefined;
  const needle = useDebounced(text.trim(), 250);
  const q = useOpPages<Schemas["MembersListOutput"]>("members.list", {
    org_id: org.id,
    limit: 100,
    ...(needle ? { q: needle } : {}),
    ...(role ? { role } : {}),
  });
  // the header's count is the org's, whatever the filters
  const count = useOpQuery<Schemas["MembersListOutput"]>("members.list", {
    org_id: org.id,
    limit: 1,
  });
  const [editing, setEditing] = useState<Member | null>(null);
  const [removing, setRemoving] = useState<Member | null>(null);
  const manage = can(org, "members:write");
  // members.update/remove refuse any change touching an owner unless the actor is an owner (Rules.owner_ok)
  const ownerMe = org.role === "owner";
  const editable = (m: Member) => manage && (ownerMe || m.role !== "owner");
  const projects = new Map(org.projects.map((p) => [p.id, p.name]));
  const rows = q.data?.pages.flatMap((p) => p.members ?? []) ?? [];
  const filtered = !!(text || role);

  const columns: Column<Member>[] = [
    {
      id: "member",
      header: t("settings.member"),
      title: (m) => `${m.name ?? ""} ${m.email ?? ""}`.trim(),
      cell: (m) => (
        <span className="flex min-w-0 items-center gap-2.5">
          <PersonAvatar name={m.name} email={m.email} id={m.id} size={24} />
          <span className="flex min-w-0 flex-col">
            <span className="truncate">
              {m.name || m.email}
              {m.id === me.member.id && (
                <span className="ms-1.5 font-normal text-muted-foreground">
                  {t("settings.you")}
                </span>
              )}
            </span>
            {m.name && (
              <span className="truncate font-normal text-meta text-muted-foreground">
                {m.email}
              </span>
            )}
          </span>
        </span>
      ),
      className: "min-w-56",
    },
    {
      id: "role",
      header: t("settings.org_role"),
      cell: (m) => (m.role ? roleLabel(m.role) : "—"),
    },
    {
      id: "projects",
      header: t("settings.project_roles"),
      cell: (m) =>
        (m.grants ?? []).length === 0 ? (
          <span className="text-muted-foreground">
            {m.role === "member" ? t("settings.no_projects") : t("settings.all_projects")}
          </span>
        ) : (
          <span className="flex flex-wrap gap-1">
            {(m.grants ?? []).slice(0, 3).map((g) => (
              <Badge key={g.project_id} variant="outline" className="max-w-48">
                <span className="truncate">
                  {projects.get(g.project_id ?? "") ?? g.project_id} · {roleLabel(g.role ?? "")}
                </span>
              </Badge>
            ))}
            {(m.grants ?? []).length > 3 && (
              <Badge variant="outline">+{(m.grants ?? []).length - 3}</Badge>
            )}
          </span>
        ),
      title: (m) =>
        (m.grants ?? [])
          .map(
            (g) =>
              `${projects.get(g.project_id ?? "") ?? g.project_id}: ${roleLabel(g.role ?? "")}`,
          )
          .join(", ") || undefined,
    },
    {
      id: "status",
      header: t("settings.status"),
      cell: (m) =>
        m.disabled ? (
          <StatusBadge status="disabled" label={t("settings.disabled")} />
        ) : (
          <StatusBadge status="active" label={t("settings.status_active")} />
        ),
    },
    {
      id: "joined",
      header: t("settings.joined"),
      cell: (m) => <Ago at={m.created_at} />,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("security.actions")}</span>,
      label: t("security.actions"),
      hideable: false,
      sticky: true,
      className: "w-10",
      cell: (m) =>
        manage && (
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("settings.member_actions", { name: m.name || m.email || "" })}
                />
              }
            >
              <MoreHorizontal aria-hidden />
            </MenuTrigger>
            <MenuPopup align="end">
              {editable(m) ? (
                <MenuItem onClick={() => setEditing(m)}>{t("settings.edit_roles")}</MenuItem>
              ) : (
                <MenuItem disabled>{t("settings.owner_only")}</MenuItem>
              )}
              {editable(m) && can(org, "members:delete") && m.id !== me.member.id && (
                <MenuItem variant="destructive" onClick={() => setRemoving(m)}>
                  {t("settings.remove_member")}
                </MenuItem>
              )}
            </MenuPopup>
          </Menu>
        ),
    },
  ];

  return (
    <SettingsPage
      title={t("settings.members")}
      meta={
        typeof count.data?.total === "number" && (
          <span className="tabular-nums">
            {t("settings.members_count", { n: formatNumber(count.data.total) })}
          </span>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="members"
          label={t("settings.members")}
          columns={columns}
          rows={q.data ? rows : undefined}
          loading={q.isPending}
          paging={q}
          rowKey={(m) => m.id ?? m.email ?? ""}
          onOpen={
            manage
              ? (m) => {
                  if (editable(m)) setEditing(m);
                }
              : undefined
          }
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "role",
                  label: t("settings.org_role"),
                  options: ORG_ROLES.map((r) => ({ value: r, label: roleLabel(r) })),
                },
              ]}
            >
              <div className="relative">
                <Search
                  aria-hidden
                  className="-translate-y-1/2 pointer-events-none absolute start-2 top-1/2 size-3.5 text-muted-foreground"
                />
                <Input
                  size="sm"
                  value={text}
                  aria-label={t("settings.search_members")}
                  placeholder={t("settings.search_members")}
                  className="w-56 ps-7"
                  onChange={(e) => set({ q: e.target.value || undefined })}
                />
              </div>
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("settings.no_member_match")}
                action={
                  <Button variant="outline" onClick={() => set({ q: undefined, role: undefined })}>
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState title={t("settings.no_members")} />
            )
          }
        />
      )}
      {editing && (
        <EditSheet org={org} ownerMe={ownerMe} member={editing} onClose={() => setEditing(null)} />
      )}
      {removing && <RemoveDialog org={org} member={removing} onClose={() => setRemoving(null)} />}
    </SettingsPage>
  );
}

function EditSheet({
  org,
  ownerMe,
  member,
  onClose,
}: {
  org: MeOrg;
  ownerMe: boolean;
  member: Member;
  onClose: () => void;
}) {
  const [role, setRole] = useState(member.role ?? "member");
  const [grants, setGrants] = useState<Record<string, string>>(() =>
    Object.fromEntries((member.grants ?? []).map((g) => [g.project_id ?? "", g.role ?? ""])),
  );
  const save = useSave("members.update", onClose);
  const roleItems = ORG_ROLES.filter((r) => ownerMe || r !== "owner").map((r) => ({
    value: r,
    label: roleLabel(r),
  }));
  const projectItems = [
    { value: "", label: t("settings.no_project_role") },
    ...PROJECT_ROLES.map((r) => ({ value: r, label: roleLabel(r) })),
  ];

  function submit() {
    const before = Object.fromEntries(
      (member.grants ?? []).map((g) => [g.project_id ?? "", g.role ?? ""]),
    );
    const next = Object.entries(grants).filter(([, r]) => r);
    const grantsChanged = JSON.stringify(Object.fromEntries(next)) !== JSON.stringify(before);
    save.mutate({
      org_id: org.id,
      member_id: member.id,
      ...(role !== member.role ? { role } : {}),
      ...(grantsChanged
        ? { grants: next.map(([project_id, r]) => ({ project_id, role: r })) }
        : {}),
    });
  }

  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:30rem]">
        <SheetHeader>
          <SheetTitle className="[overflow-wrap:anywhere]">
            {member.name || member.email}
          </SheetTitle>
          <SheetDescription className="[overflow-wrap:anywhere]">{member.email}</SheetDescription>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          <Field>
            <FieldLabel>{t("settings.org_role")}</FieldLabel>
            <Select items={roleItems} value={role} onValueChange={(v) => setRole(String(v))}>
              <SelectTrigger aria-label={t("settings.org_role")}>
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {roleItems.map((i) => (
                  <SelectItem key={i.value} value={i.value}>
                    {i.label}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            <FieldDescription>
              {t(`settings.role_help.${role}` as "settings.role_help.owner")}
            </FieldDescription>
          </Field>
          <fieldset className="flex flex-col gap-3">
            <legend className="mb-1 text-section">{t("settings.project_roles")}</legend>
            <p className="text-meta text-muted-foreground">{t("settings.project_roles_help")}</p>
            {org.projects.map((p) => (
              <div key={p.id} className="flex items-center justify-between gap-3">
                <span className="min-w-0 truncate text-body" title={p.name}>
                  {p.name}
                </span>
                <Select
                  items={projectItems}
                  value={grants[p.id] ?? ""}
                  onValueChange={(v) => setGrants((g) => ({ ...g, [p.id]: String(v ?? "") }))}
                >
                  <SelectTrigger
                    size="sm"
                    className="w-40 shrink-0"
                    aria-label={t("settings.project_role_for", { project: p.name })}
                  >
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {projectItems.map((i) => (
                      <SelectItem key={i.value} value={i.value}>
                        {i.label}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              </div>
            ))}
          </fieldset>
        </SheetBody>
        <SheetFooter>
          <Button variant="ghost" onClick={onClose}>
            {t("common.cancel")}
          </Button>
          <Button loading={save.isPending} onClick={submit}>
            {t("common.save")}
          </Button>
        </SheetFooter>
      </SheetPopup>
    </Sheet>
  );
}

function RemoveDialog({
  org,
  member,
  onClose,
}: {
  org: MeOrg;
  member: Member;
  onClose: () => void;
}) {
  const remove = useSave("members.remove", onClose, t("settings.member_removed"));
  return (
    <ConfirmDialog
      open
      onOpenChange={(o) => !o && onClose()}
      title={t("settings.remove_title", { name: member.name || member.email || "" })}
      description={t("settings.remove_body", { org: org.name })}
      confirmLabel={t("settings.remove_member")}
      pending={remove.isPending}
      onConfirm={() => remove.mutate({ org_id: org.id, member_id: member.id })}
    />
  );
}
