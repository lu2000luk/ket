// `/users` (08 §2.5): the env's users by last seen (users.list): search by app user id, anonymous id, usr_ id,
// email or name; user-property and cohort filters; "save as cohort" from the filters (cohorts.create).
import { createFileRoute, Link } from "@tanstack/react-router";
import { UsersRound } from "lucide-react";
import { useDeferredValue, useState } from "react";
import { LoadMore, PageHeader } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { SaveCohortDialog } from "@/components/data/save-cohort";
import { NoAccess, QueryError } from "@/components/states";
import { PersonAvatar } from "@/components/ui/avatar";
import { Button } from "@/components/ui/button";
import { Card, CardPanel } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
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
import { type Cohort, type Rule, type UserSummary, useOpPages, userLabel } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/users/")({ component: Users });

function Users() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const [search, setSearch] = useState("");
  const [rules, setRules] = useState<Rule[]>([]);
  const [saving, setSaving] = useState(false);
  const deferred = useDeferredValue(search.trim());
  const filters = completeRules(rules);
  const cohorts = useOpQuery<{ cohorts: Cohort[] }>(
    "cohorts.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "cohorts:read") },
  );
  const q = useOpPages<{ users: UserSummary[]; next?: string | null }>(
    "users.list",
    {
      env_id: env.id,
      limit: 100,
      ...(deferred ? { search: deferred } : {}),
      ...(filters.length ? { filters } : {}),
    },
    { staleTime: 0, enabled: can(project, "users:read") },
  );
  if (!can(project, "users:read")) return <NoAccess />;
  const users = q.data?.pages.flatMap((p) => p.users) ?? [];
  const cohortOptions = (cohorts.data?.cohorts ?? []).map((c) => ({ value: c.id, label: c.name }));

  return (
    <div className="flex flex-col gap-6 p-6">
      <PageHeader
        title={t("users.title")}
        description={t("users.body", { env: env.name })}
        actions={
          can(project, "cohorts:write") && (
            <Button
              variant="outline"
              disabled={filters.length === 0}
              onClick={() => setSaving(true)}
            >
              <UsersRound aria-hidden />
              {t("cohorts.save_as")}
            </Button>
          )
        }
      />
      <Card>
        <CardPanel className="flex flex-col gap-4">
          <Field className="max-w-md">
            <FieldLabel>{t("users.search")}</FieldLabel>
            <Input
              type="search"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder={t("users.search_placeholder")}
            />
          </Field>
          <RulesEditor
            label={t("users.filters")}
            rules={rules}
            onChange={setRules}
            scopes={["user", "cohort"]}
            cohorts={cohortOptions}
          />
        </CardPanel>
      </Card>
      {q.isPending ? (
        <Skeleton className="h-64 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : users.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("users.empty")}</p>
      ) : (
        <Table aria-label={t("users.title")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("users.user")}</TableHead>
              <TableHead>{t("users.last_seen")}</TableHead>
              <TableHead>{t("users.first_seen")}</TableHead>
              <TableHead className="text-end">{t("users.events")}</TableHead>
              <TableHead>{t("users.country")}</TableHead>
              <TableHead>{t("users.os")}</TableHead>
              <TableHead>{t("users.app_version")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {users.map((u) => (
              <TableRow key={u.user_id}>
                <TableCell className="max-w-64 truncate" title={`${userLabel(u)} · ${u.user_id}`}>
                  <Link
                    to={`${base}/users/${encodeURIComponent(u.user_id)}` as "/"}
                    className="inline-flex max-w-full items-center gap-2 font-medium"
                  >
                    <PersonAvatar name={userLabel(u)} id={u.user_id} size={20} />
                    <span className="truncate">{userLabel(u)}</span>
                  </Link>
                  <div className="truncate font-mono text-muted-foreground text-xs">
                    {u.user_id}
                  </div>
                </TableCell>
                <TableCell>{u.last_seen ? formatDateTime(u.last_seen) : "—"}</TableCell>
                <TableCell>{u.first_seen ? formatDateTime(u.first_seen) : "—"}</TableCell>
                <TableCell className="text-end tabular-nums">
                  {formatNumber(u.event_count)}
                </TableCell>
                <TableCell>{u.country ?? "—"}</TableCell>
                <TableCell>{u.os ?? "—"}</TableCell>
                <TableCell>{u.app_version ?? "—"}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      <LoadMore q={q} />
      <SaveCohortDialog
        open={saving}
        onOpenChange={setSaving}
        source={{ kind: "rules", rules: filters }}
        projectId={project.id}
        envId={env.id}
        base={base}
      />
    </div>
  );
}
