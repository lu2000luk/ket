// `/groups/$groupType/$groupKey` (08 §2.5 `/groups/$groupId`, 02 §7.3): one group as an entity page: its users
// (groups.users, canonical ids, paged) and latest events (events.list on the `group_<i>` column) in the main column,
// its properties (groups.get) and facts in the sidebar.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { EventTable } from "@/components/data/event-table";
import { LoadMore, PropList } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { DetailLayout, Facts, Page, PageHeader, Section, SidePanel } from "@/components/page";
import {
  Delayed,
  EmptyState,
  ListSkeleton,
  NoAccess,
  QueryError,
  TableSkeleton,
} from "@/components/states";
import { Ago } from "@/components/time";
import { useOpQuery } from "@/lib/api";
import { type EventRow, useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/groups/$groupType/$groupKey")({
  component: GroupPage,
});

interface Member {
  user_id: string;
  last_seen: string;
  event_count: number;
}

function GroupPage() {
  const { org, project, env } = Route.useRouteContext();
  const { groupType, groupKey } = Route.useParams();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const allowed = can(project, "users:read");
  const g = useOpQuery<{
    group_type: string;
    group_key: string;
    group_type_index: number;
    properties: Record<string, unknown>;
  }>(
    "groups.get",
    { env_id: env.id, group_type: groupType, group_key: groupKey },
    { enabled: allowed },
  );
  const users = useOpPages<{ users: Member[]; next?: string | null }>(
    "groups.users",
    { env_id: env.id, group_type: groupType, group_key: groupKey, limit: 100 },
    { enabled: allowed },
  );
  const index = g.data?.group_type_index;
  const events = useOpQuery<{ events: EventRow[] }>(
    "events.list",
    {
      env_id: env.id,
      limit: 50,
      // scope group with a type index as prop compares the `group_<i>` column
      filters: [{ scope: "group", prop: String(index), op: "eq", value: groupKey }],
    },
    { enabled: allowed && index !== undefined && can(project, "events:read"), staleTime: 0 },
  );
  if (!allowed) return <NoAccess />;
  if (g.isError) return <QueryError error={g.error} retry={() => g.refetch()} />;
  const rows = users.data?.pages.flatMap((p) => p.users);
  const href = (u: Member) => `${base}/users/${encodeURIComponent(u.user_id)}`;
  const columns: Column<Member>[] = [
    {
      id: "user",
      header: t("users.user"),
      title: (u) => u.user_id,
      cell: (u) => (
        <Link
          to={href(u) as "/"}
          className="rounded-sm font-mono text-mono hover:underline focus-visible:outline-2 focus-visible:outline-ring"
        >
          {u.user_id}
        </Link>
      ),
    },
    { id: "last_seen", header: t("users.last_seen"), cell: (u) => <Ago iso={u.last_seen} /> },
    {
      id: "events",
      header: t("users.events"),
      numeric: true,
      cell: (u) => formatNumber(u.event_count),
    },
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("groups.title"), href: `${base}/groups` }, { label: groupKey }]}
        title={<span className="font-mono">{groupKey}</span>}
        description={t("group.of_type", { type: groupType })}
      />
      <DetailLayout
        aside={
          <>
            <SidePanel title={t("group.facts")}>
              <Facts
                items={[
                  [t("groups.type"), groupType],
                  [
                    t("groups.key"),
                    <span key="k" className="font-mono text-mono">
                      {groupKey}
                    </span>,
                  ],
                  [t("group.index"), index !== undefined ? `group_${index}` : null],
                  [
                    t("groups.users"),
                    rows ? (
                      <span key="n" className="tabular-nums">
                        {formatNumber(rows.length)}
                        {users.hasNextPage ? "+" : ""}
                      </span>
                    ) : null,
                  ],
                ]}
              />
            </SidePanel>
            <SidePanel title={t("user.properties")}>
              {g.isPending ? (
                <ListSkeleton rows={3} />
              ) : (
                <PropList props={g.data.properties ?? {}} label={t("user.properties")} />
              )}
            </SidePanel>
          </>
        }
      >
        <Section title={t("groups.users")} description={t("group.users_body")}>
          {users.isError ? (
            <QueryError error={users.error} retry={() => users.refetch()} className="" />
          ) : (
            <DataGrid
              id="group-users"
              controls={false}
              label={t("groups.users")}
              columns={columns}
              rows={rows}
              rowKey={(u) => u.user_id}
              loading={users.isPending}
              onOpen={(u) => void navigate({ href: href(u) })}
              empty={<EmptyState title={t("group.no_users")} />}
              footer={<LoadMore q={users} />}
            />
          )}
        </Section>
        {can(project, "events:read") && (
          <Section title={t("groups.events")} description={t("group.events_body")}>
            {events.isPending ? (
              <Delayed>
                <TableSkeleton rows={6} />
              </Delayed>
            ) : events.isError ? (
              <QueryError error={events.error} retry={() => events.refetch()} className="" />
            ) : events.data.events.length === 0 ? (
              <EmptyState title={t("group.no_events")} description={t("group.no_events_body")} />
            ) : (
              <EventTable rows={events.data.events} label={t("groups.events")} base={base} />
            )}
          </Section>
        )}
      </DetailLayout>
    </Page>
  );
}
