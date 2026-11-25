// `/user-store` (08 §2.5, OD-18): the User Store browser by user and key. Find the user (users.list search: app user
// id, anonymous id, usr_ id, email; the choice lives in `?user=`), then browse, edit and delete their keys
// (users.kv_*) and read a single key (users.kv_get).
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowUpRight, Search } from "lucide-react";
import { type FormEvent, useState } from "react";
import { KvPanel } from "@/components/data/kv-panel";
import { JsonView } from "@/components/data/parts";
import { UserAvatar } from "@/components/data/user-avatar";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError, useOpQuery } from "@/lib/api";
import { type KvEntry, type UserSummary, userLabel } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/user-store")({ component: UserStore });

function UserStore() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const allowed = can(project, "users:read");
  const [search, setSearch] = useState("");
  const [user, setUser] = useUrlFilter("user");
  const [key, setKey] = useState("");
  const [lookup, setLookup] = useState<string | null>(null);
  const found = useOpQuery<{ users: UserSummary[] }>(
    "users.list",
    { env_id: env.id, search, limit: 20 },
    { enabled: allowed && !!search && !search.startsWith("usr_") },
  );
  const one = useOpQuery<KvEntry>(
    "users.kv_get",
    { env_id: env.id, user_id: user ?? "", key: lookup ?? "" },
    { enabled: allowed && !!user && !!lookup, retry: false },
  );
  if (!allowed) return <NoAccess />;

  function find(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const s = String(new FormData(e.currentTarget).get("q") ?? "").trim();
    setUser(s.startsWith("usr_") ? s : undefined);
    setLookup(null);
    setSearch(s);
  }

  const columns: Column<UserSummary>[] = [
    {
      id: "user",
      header: t("users.user"),
      title: (u) => u.user_id,
      cell: (u) => (
        <span className="flex min-w-0 items-center gap-2">
          <UserAvatar user={u} />
          <span className="truncate">{userLabel(u)}</span>
          <span className="truncate font-mono font-normal text-meta text-muted-foreground">
            {u.user_id}
          </span>
        </span>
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
      <PageHeader title={t("store.title")} description={t("store.body")} />
      <form className="flex max-w-xl items-center gap-2" onSubmit={find}>
        <Input
          name="q"
          type="search"
          aria-label={t("store.find")}
          placeholder={t("users.search_placeholder")}
          defaultValue={user ?? ""}
        />
        <Button type="submit">
          <Search aria-hidden />
          {t("store.find_button")}
        </Button>
      </form>
      {!user &&
        (!search ? (
          <EmptyState title={t("store.start")} description={t("store.start_body")} />
        ) : found.isError ? (
          <QueryError error={found.error} retry={() => found.refetch()} className="" />
        ) : (
          <Section title={t("store.matches")}>
            <DataGrid
              id="user-store-matches"
              controls={false}
              label={t("store.matches")}
              columns={columns}
              rows={found.data?.users}
              rowKey={(u) => u.user_id}
              loading={found.isPending}
              onOpen={(u) => setUser(u.user_id)}
              empty={
                <EmptyState
                  variant="no-results"
                  title={t("users.empty")}
                  description={t("store.no_match_body")}
                />
              }
            />
          </Section>
        ))}
      {user && (
        <>
          <Panel className="flex flex-wrap items-center justify-between gap-4 p-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span className="text-meta text-muted-foreground">{t("store.browsing")}</span>
              <span className="truncate font-mono text-mono">{user}</span>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <form
                className="flex items-center gap-2"
                onSubmit={(e) => {
                  e.preventDefault();
                  setLookup(key.trim() || null);
                }}
              >
                <Input
                  size="sm"
                  aria-label={t("store.key")}
                  placeholder={t("store.key")}
                  className="w-48 font-mono"
                  value={key}
                  onChange={(e) => setKey(e.target.value)}
                />
                <Button type="submit" size="sm" variant="outline">
                  {t("store.read")}
                </Button>
              </form>
              <Button
                size="sm"
                variant="ghost"
                render={<Link to={`${base}/users/${encodeURIComponent(user)}` as "/"} />}
              >
                {t("store.open_user")}
                <ArrowUpRight aria-hidden />
              </Button>
            </div>
          </Panel>
          {lookup &&
            (one.isPending ? (
              <Skeleton className="h-16 w-full rounded-xl" />
            ) : one.isError ? (
              one.error instanceof ApiError && one.error.status === 404 ? (
                <EmptyState
                  variant="no-results"
                  title={t("store.no_key", { key: lookup })}
                  description={t("store.no_key_body")}
                />
              ) : (
                <QueryError error={one.error} className="" />
              )
            ) : (
              <Section title={t("store.key_value", { key: lookup })}>
                <JsonView value={one.data} label={t("store.key_value", { key: lookup })} />
              </Section>
            ))}
          <KvPanel envId={env.id} userId={user} canWrite={can(project, "users:write")} />
        </>
      )}
    </Page>
  );
}
