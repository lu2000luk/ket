// `/user-store` (08 §2.5, OD-18): the User Store browser by user and key. Find the user (users.list search: app user
// id, anonymous id, usr_ id, email), then browse, edit and delete their keys (users.kv_*). A single key of a user
// reads with users.kv_get.
import { createFileRoute, Link } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { KvPanel } from "@/components/data/kv-panel";
import { JsonView, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError, useOpQuery } from "@/lib/api";
import { type KvEntry, type UserSummary, userLabel } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/user-store")({ component: UserStore });

function UserStore() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const allowed = can(project, "users:read");
  const [search, setSearch] = useState("");
  const [user, setUser] = useState<string | null>(null);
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
    setUser(s.startsWith("usr_") ? s : null);
    setSearch(s);
  }

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader title={t("store.title")} description={t("store.body")} />
      <Card>
        <CardPanel>
          <form className="flex flex-wrap items-end gap-2" onSubmit={find}>
            <Field className="w-96">
              <FieldLabel>{t("store.find")}</FieldLabel>
              <Input name="q" type="search" placeholder={t("users.search_placeholder")} />
            </Field>
            <Button type="submit">{t("store.find_button")}</Button>
          </form>
        </CardPanel>
      </Card>
      {!user &&
        search &&
        (found.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : found.isError ? (
          <QueryError error={found.error} retry={() => found.refetch()} />
        ) : found.data.users.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("users.empty")}</p>
        ) : (
          <ul aria-label={t("store.matches")} className="flex flex-col gap-1">
            {found.data.users.map((u) => (
              <li key={u.user_id}>
                <Button variant="link" className="h-auto p-0" onClick={() => setUser(u.user_id)}>
                  {userLabel(u)}
                </Button>{" "}
                <span className="font-mono text-muted-foreground text-xs">{u.user_id}</span>
              </li>
            ))}
          </ul>
        ))}
      {user && (
        <Card>
          <CardHeader className="flex flex-row flex-wrap items-start justify-between gap-2">
            <div>
              <CardTitle className="font-mono">{user}</CardTitle>
              <CardDescription>
                <Link to={`${base}/users/${encodeURIComponent(user)}` as "/"}>
                  {t("store.open_user")}
                </Link>
              </CardDescription>
            </div>
            <form
              className="flex items-end gap-2"
              onSubmit={(e) => {
                e.preventDefault();
                setLookup(key.trim() || null);
              }}
            >
              <Field className="w-56">
                <FieldLabel>{t("store.key")}</FieldLabel>
                <Input value={key} onChange={(e) => setKey(e.target.value)} />
              </Field>
              <Button type="submit" variant="outline">
                {t("store.read")}
              </Button>
            </form>
          </CardHeader>
          <CardPanel className="flex flex-col gap-4">
            {lookup &&
              (one.isPending ? (
                <Skeleton className="h-16 w-full" />
              ) : one.isError ? (
                one.error instanceof ApiError && one.error.status === 404 ? (
                  <p className="text-muted-foreground text-sm">
                    {t("store.no_key", { key: lookup })}
                  </p>
                ) : (
                  <QueryError error={one.error} />
                )
              ) : (
                <JsonView value={one.data} label={t("store.key_value", { key: lookup })} />
              ))}
            <KvPanel envId={env.id} userId={user} canWrite={can(project, "users:write")} />
          </CardPanel>
        </Card>
      )}
    </div>
  );
}
