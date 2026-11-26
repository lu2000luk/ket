// `/:org/settings/shares` (08 §2.5 Org, §2.14): every public link and embed of the org in one table: what it
// shares, where, how (link or embed, signed), who made it, until when, when it was last viewed; revoke in place.
// Status, mode and project are URL chips; revoked shares are listed only when the status chip asks for them.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import {
  Ban,
  Code2,
  Ellipsis,
  LayoutDashboard,
  LineChart,
  Link2,
  SquareArrowOutUpRight,
} from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { Page, PageHeader } from "@/components/page";
import { shareName } from "@/components/shares/share-dialog";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import type { Share } from "@/lib/shares";
import { toast } from "@/lib/toast";

// a live share whose dashboard or insight was deleted serves nothing (its page is 404): shown as its own status
type RowStatus = Share["status"] | "target_deleted";
const rowStatus = (s: Share): RowStatus =>
  s.status === "active" && s.target_name === null ? "target_deleted" : s.status;

type SearchParams = { status?: string; mode?: string; project?: string; search?: string };

export const Route = createFileRoute("/$org/settings/shares")({
  validateSearch: (s: Record<string, unknown>): SearchParams =>
    Object.fromEntries(
      ["status", "mode", "project", "search"]
        .filter((k) => typeof s[k] === "string" && s[k])
        .map((k) => [k, s[k] as string]),
    ),
  component: Shares,
});

interface Member {
  id: string;
  name: string | null;
  email: string;
}

function Shares() {
  const { org } = Route.useRouteContext();
  const api = useApi();
  const [status] = useUrlFilter("status");
  const [mode] = useUrlFilter("mode");
  const [projectSlug] = useUrlFilter("project");
  const [search, setSearch] = useUrlFilter("search");
  const allowed = can(org, "dashboards:share");
  const [revoking, setRevoking] = useState<Share | null>(null);
  const project = org.projects.find((p) => p.slug === projectSlug);
  const input = {
    org_id: org.id,
    limit: 100,
    ...(project ? { project_id: project.id } : {}),
    ...(status === "revoked" ? { include_revoked: true } : {}),
  };
  const list = useInfiniteQuery({
    queryKey: ["shares.list", input, "pages"],
    enabled: allowed,
    queryFn: ({ pageParam, signal }) =>
      api.op<{ shares: Share[]; next: string | null }>(
        "shares.list",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const members = useOpQuery<{ members: Member[] }>(
    "members.list",
    { org_id: org.id, limit: 200 },
    { enabled: allowed && can(org, "members:read") },
  );
  const revoke = useOpMutation<Share>("shares.revoke", {
    onSuccess: () => toast.success(t("share.revoked")),
    onError: (e) => toast.error(e),
  });

  if (!allowed) return <NoAccess />;

  const who = new Map((members.data?.members ?? []).map((m) => [m.id, m.name || m.email]));
  const where = (s: Share) => {
    const p = org.projects.find((x) => x.id === s.project_id);
    const e = p?.environments.find((x) => x.id === s.env_id);
    return { p, e };
  };
  const href = (s: Share) => {
    const { p, e } = where(s);
    if (!p || !e) return undefined;
    return `/${org.slug}/${p.slug}/${e.slug}/${s.target_type === "dashboard" ? "dashboards" : "insights"}/${s.target_id}`;
  };
  const needle = (search ?? "").trim().toLowerCase();
  const rows = (list.data?.pages.flatMap((p) => p.shares) ?? []).filter(
    (s) =>
      (!status || rowStatus(s) === status) &&
      (!mode || s.mode === mode) &&
      (!needle ||
        (s.target_name ?? "").toLowerCase().includes(needle) ||
        (s.label ?? "").toLowerCase().includes(needle)),
  );

  const columns: Column<Share>[] = [
    {
      id: "target",
      header: t("share.col_target"),
      className: "min-w-64",
      title: (s) => s.target_name ?? undefined,
      cell: (s) => {
        const Icon = s.target_type === "dashboard" ? LayoutDashboard : LineChart;
        const link = href(s);
        const name = s.target_name ?? t("share.target_deleted");
        return (
          <span className="flex min-w-0 items-center gap-2">
            <Icon aria-hidden className="size-4 shrink-0 text-muted-foreground" />
            <span className="flex min-w-0 flex-col">
              {link && s.target_name ? (
                <Link
                  to={link as "/"}
                  className="truncate font-medium outline-none hover:underline focus-visible:underline"
                >
                  {name}
                </Link>
              ) : (
                <span className="truncate font-medium text-muted-foreground">{name}</span>
              )}
              <span className="flex min-w-0 items-center gap-1 text-meta text-muted-foreground">
                {s.mode === "link" ? (
                  <Link2 aria-hidden className="size-3.5 shrink-0" />
                ) : (
                  <Code2 aria-hidden className="size-3.5 shrink-0" />
                )}
                <span className="truncate">
                  {s.label || shareName(s)}
                  {s.signed && ` · ${t("share.signed_short")}`}
                </span>
              </span>
            </span>
          </span>
        );
      },
    },
    {
      id: "status",
      header: t("share.col_status"),
      className: "w-32",
      cell: (s) => <StatusBadge status={rowStatus(s)} label={t(`share.status_${rowStatus(s)}`)} />,
    },
    {
      id: "where",
      header: t("share.col_where"),
      // the first columns to go on narrow screens
      className: "hidden w-40 max-w-40 lg:table-cell",
      title: (s) => {
        const { p, e } = where(s);
        return p && e ? `${p.name} / ${e.name}` : undefined;
      },
      cell: (s) => {
        const { p, e } = where(s);
        return (
          <span className="block truncate text-muted-foreground">
            {p ? `${p.name} / ${e?.name ?? "—"}` : "—"}
          </span>
        );
      },
    },
    {
      id: "expires",
      header: t("share.col_expires"),
      className: "w-28",
      cell: (s) => (
        <time
          dateTime={s.expires_at}
          title={formatDateTime(s.expires_at)}
          className="text-muted-foreground tabular-nums"
        >
          {formatAgo(s.expires_at)}
        </time>
      ),
    },
    {
      id: "viewed",
      header: t("share.col_viewed"),
      className: "w-32",
      cell: (s) =>
        s.last_viewed_at ? (
          <time
            dateTime={s.last_viewed_at}
            title={formatDateTime(s.last_viewed_at)}
            className="text-muted-foreground tabular-nums"
          >
            {formatAgo(s.last_viewed_at)}
          </time>
        ) : (
          <span className="text-muted-foreground">{t("share.never")}</span>
        ),
    },
    {
      id: "owner",
      header: t("share.col_owner"),
      className: "hidden w-32 max-w-32 xl:table-cell",
      defaultHidden: !can(org, "members:read"),
      title: (s) => who.get(s.created_by) ?? s.created_by,
      cell: (s) => (
        <span className="block truncate text-muted-foreground">
          {who.get(s.created_by) ?? s.created_by}
        </span>
      ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("insights.actions")}</span>,
      label: t("insights.actions"),
      hideable: false,
      className: "w-12 text-end",
      cell: (s) => {
        const link = href(s);
        if (s.status !== "active" && !(link && s.target_name)) return null;
        return (
          <Menu>
            <MenuTrigger
              render={
                <Button
                  variant="ghost"
                  size="icon-sm"
                  aria-label={t("insights.actions_for", { name: s.target_name ?? shareName(s) })}
                />
              }
            >
              <Ellipsis aria-hidden />
            </MenuTrigger>
            <MenuPopup align="end">
              {link && s.target_name && (
                <MenuItem render={<Link to={link as "/"} />}>
                  <SquareArrowOutUpRight aria-hidden />
                  {t(s.target_type === "dashboard" ? "share.open_dashboard" : "share.open_insight")}
                </MenuItem>
              )}
              {s.status === "active" && (
                <>
                  {link && s.target_name && <MenuSeparator />}
                  <MenuItem variant="destructive" onClick={() => setRevoking(s)}>
                    <Ban aria-hidden />
                    {t("share.revoke_ellipsis")}
                  </MenuItem>
                </>
              )}
            </MenuPopup>
          </Menu>
        );
      },
    },
  ];

  const filtered = !!(status || mode || project || needle);

  return (
    <Page>
      <PageHeader title={t("share.settings_title")} description={t("share.settings_body")} />
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="shares"
          label={t("share.settings_title")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(s) => s.id}
          loading={list.isPending}
          toolbar={
            <FilterBar
              className="flex-1"
              filters={[
                {
                  key: "status",
                  label: t("share.col_status"),
                  options: (["active", "expired", "revoked", "target_deleted"] as const).map(
                    (v) => ({
                      value: v,
                      label: t(`share.status_${v}`),
                    }),
                  ),
                },
                {
                  key: "mode",
                  label: t("share.col_mode"),
                  options: (["link", "embed"] as const).map((v) => ({
                    value: v,
                    label: t(`share.mode_${v}`),
                  })),
                },
                {
                  key: "project",
                  label: t("share.col_project"),
                  options: org.projects.map((p) => ({ value: p.slug, label: p.name })),
                },
              ]}
            >
              <Input
                type="search"
                aria-label={t("share.search")}
                placeholder={t("share.search_placeholder")}
                className="h-7 w-56"
                value={search ?? ""}
                onChange={(e) => setSearch(e.target.value || undefined)}
              />
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState variant="no-results" title={t("share.none_match")} />
            ) : (
              <EmptyState title={t("share.empty")} description={t("share.empty_body")} />
            )
          }
          footer={
            list.hasNextPage && (
              <div className="flex justify-center">
                <Button
                  variant="ghost"
                  size="sm"
                  loading={list.isFetchingNextPage}
                  onClick={() => void list.fetchNextPage()}
                >
                  {t("share.load_more")}
                </Button>
              </div>
            )
          }
        />
      )}
      <ConfirmDialog
        open={!!revoking}
        title={t("share.revoke_title")}
        body={t("share.revoke_body")}
        action={t("share.revoke")}
        onClose={() => setRevoking(null)}
        onConfirm={() => {
          if (revoking) revoke.mutate({ env_id: revoking.env_id, id: revoking.id });
          setRevoking(null);
        }}
      />
    </Page>
  );
}
