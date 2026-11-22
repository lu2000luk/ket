// `/groups/$groupType/$groupKey` (08 §2.5 `/groups/$groupId`, 02 §7.3): one group: its properties (groups.get),
// its users (groups.users, canonical ids, paged) and its latest events (events.list on the `group_<i>` column).
import { createFileRoute, Link } from "@tanstack/react-router";
import { EventTable } from "@/components/data/event-table";
import { LoadMore, PageHeader, PropList } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { type EventRow, useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/groups/$groupType/$groupKey")({
  component: GroupPage,
});

function GroupPage() {
  const { org, project, env } = Route.useRouteContext();
  const { groupType, groupKey } = Route.useParams();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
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
  const users = useOpPages<{
    users: { user_id: string; last_seen: string; event_count: number }[];
    next?: string | null;
  }>(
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
  const rows = users.data?.pages.flatMap((p) => p.users) ?? [];

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={<span className="font-mono">{groupKey}</span>} description={groupType} />
      <div className="grid gap-6 lg:grid-cols-2">
        <Card>
          <CardHeader>
            <CardTitle>{t("user.properties")}</CardTitle>
          </CardHeader>
          <CardPanel>
            {g.isPending ? (
              <Skeleton className="h-24 w-full" />
            ) : (
              <PropList props={g.data.properties ?? {}} label={t("user.properties")} />
            )}
          </CardPanel>
        </Card>
        <Card>
          <CardHeader>
            <CardTitle>{t("groups.users")}</CardTitle>
          </CardHeader>
          <CardPanel>
            {users.isPending ? (
              <Skeleton className="h-24 w-full" />
            ) : users.isError ? (
              <QueryError error={users.error} retry={() => users.refetch()} />
            ) : rows.length === 0 ? (
              <p className="text-muted-foreground text-sm">{t("data.none")}</p>
            ) : (
              <Table aria-label={t("groups.users")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("users.user")}</TableHead>
                    <TableHead>{t("users.last_seen")}</TableHead>
                    <TableHead className="text-end">{t("users.events")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {rows.map((u) => (
                    <TableRow key={u.user_id}>
                      <TableCell className="font-mono text-xs">
                        <Link to={`${base}/users/${encodeURIComponent(u.user_id)}` as "/"}>
                          {u.user_id}
                        </Link>
                      </TableCell>
                      <TableCell>{formatDateTime(u.last_seen)}</TableCell>
                      <TableCell className="text-end tabular-nums">
                        {formatNumber(u.event_count)}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )}
            <LoadMore q={users} />
          </CardPanel>
        </Card>
      </div>
      {can(project, "events:read") && (
        <section className="flex flex-col gap-2">
          <h2 className="font-semibold text-lg">{t("groups.events")}</h2>
          {events.isPending ? (
            <Skeleton className="h-32 w-full" />
          ) : events.isError ? (
            <QueryError error={events.error} retry={() => events.refetch()} />
          ) : events.data.events.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("explore.empty")}</p>
          ) : (
            <EventTable rows={events.data.events} label={t("groups.events")} base={base} />
          )}
        </section>
      )}
    </div>
  );
}
