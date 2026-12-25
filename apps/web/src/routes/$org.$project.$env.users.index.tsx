// `/users` (08 §2.5): the env's users by last seen (users.list) on the house DataGrid. Search by app user id,
// anonymous id, usr_ id, email or name (`?q=`, in the URL); user-property and cohort filters; "Save as cohort" from
// the filters (cohorts.create). A row opens a quick-look drawer (profile facts and properties, "Open profile");
// the name links to the full page.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ArrowUpRight, UsersRound } from "lucide-react";
import { useDeferredValue, useState } from "react";
import { PropList } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { SaveCohortDialog } from "@/components/data/save-cohort";
import { UserAvatar } from "@/components/data/user-avatar";
import { type Column, DataGrid } from "@/components/data-grid";
import { useUrlFilter } from "@/components/filter-bar";
import { aggregateSource, useAnalyticsSources } from "@/components/insights/vocab";
import { Facts, Page, PageHeader } from "@/components/page";
import { AggregateOnly, EmptyState, NoAccess, QueryError } from "@/components/states";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { PlatformsInline } from "@/components/users/platforms";
import { useOpQuery } from "@/lib/api";
import { type Cohort, type Rule, type UserSummary, useOpPages, userLabel } from "@/lib/data";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/users/")({ component: Users });

function Users() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const [q0, setQ] = useUrlFilter("q");
  const [search, setSearch] = useState(q0 ?? "");
  const [rules, setRules] = useState<Rule[]>([]);
  const [saving, setSaving] = useState(false);
  const [peek, setPeek] = useState<UserSummary | null>(null);
  const deferred = useDeferredValue(search.trim());
  const filters = completeRules(rules);
  // users seen by the SDK list as usual; an empty list under a totals-only primary source says why
  const totals = aggregateSource(useAnalyticsSources(project, env));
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
  const users = q.data?.pages.flatMap((p) => p.users);
  const cohortOptions = (cohorts.data?.cohorts ?? []).map((c) => ({ value: c.id, label: c.name }));
  const href = (u: UserSummary) => `${base}/users/${encodeURIComponent(u.user_id)}`;
  const narrowed = !!deferred || filters.length > 0;

  const columns: Column<UserSummary>[] = [
    {
      id: "user",
      header: t("users.user"),
      title: (u) => `${userLabel(u)} · ${u.user_id}`,
      cell: (u) => (
        <span className="flex min-w-0 items-center gap-2">
          <UserAvatar user={u} />
          <Link
            to={href(u) as "/"}
            className="truncate rounded-sm hover:underline focus-visible:outline-2 focus-visible:outline-ring"
          >
            {userLabel(u)}
          </Link>
          {userLabel(u) !== u.user_id && (
            <span className="hidden truncate font-mono font-normal text-meta text-muted-foreground xl:inline">
              {u.user_id}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "last_seen",
      header: t("users.last_seen"),
      cell: (u) => <Ago iso={u.last_seen} />,
    },
    {
      id: "first_seen",
      header: t("users.first_seen"),
      defaultHidden: true,
      cell: (u) => <Ago iso={u.first_seen} />,
    },
    {
      id: "events",
      header: t("users.events"),
      numeric: true,
      cell: (u) => formatNumber(u.event_count),
    },
    { id: "country", header: t("users.country"), cell: (u) => u.country ?? "—" },
    {
      id: "os",
      header: t("users.os"),
      cell: (u) => (u.os?.length ? <PlatformsInline os={u.os} /> : "—"),
    },
    {
      id: "app_version",
      header: t("users.app_version"),
      cell: (u) => <span className="font-mono text-mono">{u.app_version ?? "—"}</span>,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("users.title")}
        actions={
          can(project, "cohorts:write") && (
            <Button
              variant="outline"
              disabled={filters.length === 0}
              title={filters.length === 0 ? t("users.save_needs_filter") : undefined}
              onClick={() => setSaving(true)}
            >
              <UsersRound aria-hidden />
              {t("cohorts.save_as")}
            </Button>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="users"
          label={t("users.title")}
          columns={columns}
          rows={q.isPending ? undefined : users}
          rowKey={(u) => u.user_id}
          loading={q.isPending}
          onOpen={setPeek}
          rowId={(u) => u.user_id}
          toolbar={
            <div className="flex min-w-0 flex-1 flex-col gap-2">
              <Input
                type="search"
                size="sm"
                aria-label={t("users.search")}
                placeholder={t("users.search_placeholder")}
                className="max-w-md"
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value);
                  setQ(e.target.value.trim() || undefined);
                }}
              />
              <RulesEditor
                label={t("users.filters")}
                rules={rules}
                onChange={setRules}
                scopes={["user", "cohort"]}
                cohorts={cohortOptions}
              />
            </div>
          }
          empty={
            narrowed ? (
              <EmptyState
                variant="no-results"
                title={t("users.empty")}
                description={t("users.empty_filtered_body")}
                action={
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={() => {
                      setSearch("");
                      setQ(undefined);
                      setRules([]);
                    }}
                  >
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : totals ? (
              <AggregateOnly
                what={t("users.title")}
                description={t("source.aggregate_only_users", { name: totals.name ?? "" })}
              />
            ) : (
              <EmptyState
                title={t("users.none")}
                description={t("users.none_body")}
                action={
                  <Button
                    size="sm"
                    variant="outline"
                    render={<Link to={`${base}/settings/ingest` as "/"} />}
                  >
                    {t("overview.setup_ingest")}
                  </Button>
                }
              />
            )
          }
          paging={q}
        />
      )}
      <UserPeek
        user={peek}
        onClose={() => setPeek(null)}
        onOpen={(u) => void navigate({ href: href(u) })}
      />
      <SaveCohortDialog
        open={saving}
        onOpenChange={setSaving}
        source={{ kind: "rules", rules: filters }}
        projectId={project.id}
        envId={env.id}
        base={base}
      />
    </Page>
  );
}

/** The quick look of a user row (DESIGN.md "Lists → detail"). */
function UserPeek({
  user: u,
  onClose,
  onOpen,
}: {
  user: UserSummary | null;
  onClose: () => void;
  onOpen: (u: UserSummary) => void;
}) {
  return (
    <Sheet open={!!u} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right">
        {u && (
          <>
            <SheetHeader>
              <div className="flex min-w-0 items-center gap-3">
                <UserAvatar user={u} size="lg" />
                <div className="flex min-w-0 flex-col">
                  <SheetTitle className="truncate">{userLabel(u)}</SheetTitle>
                  <SheetDescription className="truncate font-mono">{u.user_id}</SheetDescription>
                </div>
              </div>
            </SheetHeader>
            <SheetBody className="flex flex-col gap-6">
              <Facts
                label={t("user.profile")}
                items={[
                  [t("users.last_seen"), u.last_seen ? formatDateTime(u.last_seen) : null],
                  [t("users.first_seen"), u.first_seen ? formatDateTime(u.first_seen) : null],
                  [
                    t("users.events"),
                    <span key="n" className="tabular-nums">
                      {formatNumber(u.event_count)}
                    </span>,
                  ],
                  [t("user.app_user_id"), u.app_user_id],
                  [t("users.country"), u.country],
                  [
                    t("users.os"),
                    u.os?.length ? <PlatformsInline key="os" os={u.os} max={4} /> : null,
                  ],
                  [t("users.app_version"), u.app_version],
                ]}
              />
              <section className="flex flex-col gap-2">
                <h3 className="text-section">{t("user.properties")}</h3>
                <PropList props={u.properties ?? {}} label={t("user.properties")} />
              </section>
            </SheetBody>
            <SheetFooter>
              <Button size="sm" onClick={() => onOpen(u)}>
                {t("users.open_profile")}
                <ArrowUpRight aria-hidden />
              </Button>
            </SheetFooter>
          </>
        )}
      </SheetPopup>
    </Sheet>
  );
}
