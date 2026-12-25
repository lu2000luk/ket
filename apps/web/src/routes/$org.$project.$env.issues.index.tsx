// Crash issues (08 §2.5 `/issues`, 06 §2.7): `issues.list` with the status as tabs, filters as URL chips, the
// `is:` / `release:` / `tag:` search and the sort in the URL, keyset "Load more", a frequency sparkline per row
// (`issues.trends`, 24 h or 14 d), priority 1..5, and bulk resolve / ignore / reopen / assign
// (`issues.bulk_update`) and merge (`issues.merge`) from the selection bar.
import { useInfiniteQuery, useQueries } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { BellOff, Check, GitMerge, ListTree, RotateCcw, Search, UserCheck } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Sparkline } from "@/components/charts/sparkline";
import { assigneeLabel, useMemberNames } from "@/components/crashes/assignee";
import {
  type IssueChanges,
  PriorityBadge,
  StateBadge,
  StatusActions,
} from "@/components/crashes/issue-parts";
import { levelTone } from "@/components/crashes/occurrence-view";
import { ViewBand } from "@/components/dashboards/view-page";
import { Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, SelectionBar } from "@/components/detail";
import { FilterBar, type FilterDef, OptionMenu } from "@/components/filter-bar";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { opQuery, useApi, useOpMutation } from "@/lib/api";
import {
  type Issue,
  type IssuePage,
  LEVELS,
  SORTS,
  STATUSES,
  SUBSTATUSES,
  type Trends,
} from "@/lib/crashes";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export interface IssueSearch {
  status?: (typeof STATUSES)[number];
  substatus?: (typeof SUBSTATUSES)[number];
  level?: (typeof LEVELS)[number];
  assignee?: string;
  priority_min?: number;
  release?: string;
  query?: string;
  sort?: (typeof SORTS)[number];
  period?: "14d";
}

const str = (v: unknown, max: number) =>
  typeof v === "string" && v !== "" && v.length <= max ? v : undefined;
const pick = <T extends string>(all: readonly T[], v: unknown) => all.find((x) => x === v);

export function parseIssueSearch(s: Record<string, unknown>): IssueSearch {
  const prio = Number(s.priority_min);
  const out: IssueSearch = {
    status: pick(STATUSES, s.status),
    substatus: pick(SUBSTATUSES, s.substatus),
    level: pick(LEVELS, s.level),
    assignee: str(s.assignee, 64),
    priority_min: Number.isInteger(prio) && prio >= 1 && prio <= 5 ? prio : undefined,
    release: str(s.release, 200),
    query: str(s.query, 500),
    sort: pick(SORTS, s.sort),
    period: s.period === "14d" ? "14d" : undefined,
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined)) as IssueSearch;
}

export const Route = createFileRoute("/$org/$project/$env/issues/")({
  validateSearch: parseIssueSearch,
  head: () => ({ meta: [{ title: `${t("issues.title")} · Ket` }] }),
  component: IssuesPage,
});

const PAGE = 50;

function IssuesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  const navigate = useNavigate({ from: Route.fullPath });
  if (!can(project, "issues:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("issues.title")}
        actions={
          can(project, "crashes:read") && (
            <Button
              variant="ghost"
              render={<Link to="/$org/$project/$env/crashes" params={params} />}
            >
              <ListTree aria-hidden />
              {t("issues.all_occurrences")}
            </Button>
          )
        }
      />
      <ViewBand viewKey="reliability" label={t("views.band.reliability")} />
      <Tabs
        value={search.status ?? "unresolved"}
        onValueChange={(v) =>
          void navigate({
            search: parseIssueSearch({ ...search, status: v === "unresolved" ? undefined : v }),
          })
        }
      >
        <TabsList aria-label={t("issues.status")}>
          {STATUSES.map((s) => (
            <TabsTab key={s} value={s}>
              {t(`issues.status_${s}` as MessageKey)}
            </TabsTab>
          ))}
        </TabsList>
      </Tabs>
      {/* keyed: a new search starts with no selection, so bulk actions never hit rows no longer listed */}
      <IssueTable key={JSON.stringify(search)} search={search} />
    </Page>
  );
}

function SearchBox({ search }: { search: IssueSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [query, setQuery] = useState(search.query ?? "");
  function submit(e: FormEvent) {
    e.preventDefault();
    void navigate({ search: parseIssueSearch({ ...search, query: query.trim() }) });
  }
  return (
    <form
      aria-label={t("issues.search")}
      className="relative flex w-full min-w-0 max-w-md items-center"
      onSubmit={submit}
    >
      <Input
        aria-label={t("issues.search")}
        size="sm"
        className="font-mono [&_input]:pe-8 [&_input]:text-ellipsis"
        value={query}
        maxLength={500}
        placeholder={t("issues.search_placeholder")}
        onChange={(e) => setQuery(e.target.value)}
      />
      <Button
        type="submit"
        size="icon-xs"
        variant="ghost"
        className="absolute end-1"
        aria-label={t("issues.search_go")}
        title={t("issues.search_go")}
      >
        <Search aria-hidden />
      </Button>
    </form>
  );
}

function useFilters(search: IssueSearch): FilterDef[] {
  const opts = (all: readonly string[], prefix: string) =>
    all.map((v) => ({ value: v, label: t(`${prefix}${v}` as MessageKey) }));
  // free values from a link (a release, a member id) show as a removable chip of their own
  const free = (key: keyof IssueSearch, label: string) =>
    search[key] !== undefined
      ? [{ key, label, options: [{ value: String(search[key]), label: String(search[key]) }] }]
      : [];
  return [
    {
      key: "substatus",
      label: t("issues.substatus"),
      options: opts(SUBSTATUSES, "issues.substatus_"),
    },
    {
      key: "level",
      label: t("crashes.level"),
      options: LEVELS.map((l) => ({ value: l, label: l })),
    },
    {
      key: "priority_min",
      label: t("issues.priority"),
      options: [5, 4, 3, 2].map((p) => ({
        value: String(p),
        label: t("issues.priority_min", { n: p }),
      })),
    },
    ...(search.assignee && !["me", "none"].includes(search.assignee)
      ? free("assignee", t("issues.assignee"))
      : [
          {
            key: "assignee",
            label: t("issues.assignee"),
            options: [
              { value: "me", label: t("issues.assigned_me") },
              { value: "none", label: t("issues.unassigned") },
            ],
          },
        ]),
    ...free("release", t("crashes.release")),
  ];
}

function IssueTable({ search }: { search: IssueSearch }) {
  const api = useApi();
  const { env, org, me, project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate({ from: Route.fullPath });
  const { period, ...filters } = search;
  const input = { env_id: env.id, ...filters, limit: PAGE };
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [merging, setMerging] = useState(false);
  const names = useMemberNames(org);
  const filterDefs = useFilters(search);
  const q = useInfiniteQuery({
    queryKey: ["issues.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<IssuePage>("issues.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    staleTime: 0,
    refetchOnWindowFocus: false,
  });
  const pages = q.data?.pages ?? [];
  // one trends query per loaded page (≤ 50 ids each)
  const trends = useQueries({
    queries: pages.map((p) => ({
      ...opQuery<Trends>(api, "issues.trends", {
        env_id: env.id,
        ids: p.issues.map((i) => i.id),
        period: period ?? "24h",
      }),
      enabled: p.issues.length > 0,
    })),
  });
  const counts = new Map<string, number[]>();
  for (const tq of trends) for (const s of tq.data?.issues ?? []) counts.set(s.id, s.counts);

  const writable = can(project, "issues:write");
  const bulk = useOpMutation<unknown>("issues.bulk_update", {
    onSuccess: () => {
      setSelected(new Set());
      toast.success(t("issues.updated"));
    },
    onError: (e) => toast.error(e),
  });
  const merge = useOpMutation<unknown>("issues.merge", {
    onSuccess: () => {
      setSelected(new Set());
      setMerging(false);
      toast.success(t("issues.merged"));
    },
    onError: (e) => toast.error(e),
  });

  const rows = q.data ? pages.flatMap((p) => p.issues) : undefined;
  const list = rows ?? [];
  const chosen = list.filter((r) => selected.has(r.id));
  const all = list.length > 0 && chosen.length === list.length;
  const toggle = (id: string, on: boolean) =>
    setSelected((s) => {
      const n = new Set(s);
      if (on) n.add(id);
      else n.delete(id);
      return n;
    });
  const apply = (changes: IssueChanges, ids = chosen.map((r) => r.id)) =>
    bulk.mutate({ env_id: env.id, ids, ...changes });
  // the busiest issue keeps its id; the others fold into it
  const target = [...chosen].sort((a, b) => b.times_seen - a.times_seen)[0];
  const trendPeriod = period ?? "24h";
  const filtered = Object.keys(search).some((k) => k !== "status");

  const columns: Column<Issue>[] = [
    {
      id: "issue",
      header: writable ? (
        <span className="flex items-center gap-3">
          <Checkbox
            aria-label={t("issues.select_all")}
            checked={all}
            indeterminate={chosen.length > 0 && !all}
            onCheckedChange={(on) => setSelected(on ? new Set(list.map((r) => r.id)) : new Set())}
          />
          {t("issues.issue")}
        </span>
      ) : (
        t("issues.issue")
      ),
      label: t("issues.issue"),
      className: "min-w-60",
      title: (r) => r.title,
      cell: (r) => (
        <span className="flex min-w-0 items-start gap-3 py-1.5">
          {writable && (
            <span className="flex pt-0.5">
              <Checkbox
                aria-label={t("issues.select", { id: r.short_id })}
                checked={selected.has(r.id)}
                onCheckedChange={(on) => toggle(r.id, on === true)}
              />
            </span>
          )}
          <span className="flex min-w-0 flex-col gap-0.5">
            <Link
              to="/$org/$project/$env/issues/$issueId"
              params={{ ...params, issueId: r.id }}
              className="truncate font-medium outline-none hover:underline focus-visible:underline"
            >
              {r.title}
            </Link>
            <span className="flex min-w-0 items-center gap-2 font-normal text-meta text-muted-foreground">
              <span className="shrink-0 text-mono">{r.short_id}</span>
              <StatusBadge tone={levelTone(r.level)} label={r.level} />
              {r.status === "unresolved" && r.substatus !== "ongoing" && <StateBadge issue={r} />}
              {r.overflow && <StatusBadge tone="warning" label={t("issues.overflow")} />}
              {r.culprit && (
                <span className="min-w-0 truncate text-mono" title={r.culprit}>
                  {r.culprit}
                </span>
              )}
            </span>
          </span>
        </span>
      ),
    },
    {
      id: "trend",
      header: t(trendPeriod === "14d" ? "issues.period_14d" : "issues.period_24h"),
      label: t("issues.trend"),
      className: "w-28 max-lg:hidden",
      cell: (r) => {
        const c = counts.get(r.id);
        if (!c) return <Skeleton className="h-6 w-24" />;
        const total = c.reduce((a, b) => a + b, 0);
        return (
          <Sparkline
            values={c}
            label={t(trendPeriod === "14d" ? "issues.trend_label_14d" : "issues.trend_label_24h", {
              n: formatNumber(total),
            })}
          />
        );
      },
    },
    {
      id: "events",
      header: t("issues.events"),
      numeric: true,
      cell: (r) => formatNumber(r.times_seen),
    },
    {
      id: "priority",
      header: t("issues.priority"),
      cell: (r) => <PriorityBadge issue={r} />,
    },
    {
      id: "last_seen",
      header: t("issues.last_seen"),
      className: "whitespace-nowrap",
      cell: (r) => <Ago iso={r.last_seen_at} />,
    },
    {
      id: "first_seen",
      header: t("issues.first_seen"),
      className: "whitespace-nowrap max-lg:hidden",
      cell: (r) => (
        <span className="flex flex-col">
          <Ago iso={r.first_seen_at} />
          {r.first_release && (
            <span
              className="max-w-40 truncate text-mono text-muted-foreground"
              title={r.first_release}
            >
              {r.first_release}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "assignee",
      header: t("issues.assignee"),
      cell: (r) =>
        assigneeLabel(r.assignee_id, me.member.id, names) ?? (
          <span className="text-muted-foreground">{t("issues.unassigned")}</span>
        ),
    },
  ];

  return (
    <div className="flex flex-col gap-3">
      {writable && chosen.length > 0 && (
        <SelectionBar
          label={t("issues.bulk")}
          count={chosen.length}
          clearLabel={t("issues.clear_selection")}
          onClear={() => setSelected(new Set())}
        >
          <StatusActions size="sm" onChange={apply} pending={bulk.isPending} />
          <Button
            size="sm"
            variant="outline"
            disabled={bulk.isPending}
            onClick={() => apply({ assignee: me.member.id })}
          >
            <UserCheck aria-hidden />
            {t("issues.assign_me")}
          </Button>
          {chosen.length > 1 && (
            <Button
              size="sm"
              variant="outline"
              // issues.merge takes one target and at most 100 sources
              disabled={chosen.length > 101}
              title={chosen.length > 101 ? t("issues.merge_max") : undefined}
              onClick={() => setMerging(true)}
            >
              <GitMerge aria-hidden />
              {t("issues.merge")}
            </Button>
          )}
        </SelectionBar>
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="issues"
          label={t("issues.title")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={(r) =>
            void navigate({
              to: "/$org/$project/$env/issues/$issueId",
              params: { ...params, issueId: r.id },
            })
          }
          rowActions={(r) => [
            writable &&
              r.status === "unresolved" && {
                id: "resolve",
                label: t("issues.resolve"),
                icon: <Check aria-hidden />,
                onSelect: () => apply({ status: "resolved" }, [r.id]),
              },
            writable &&
              r.status === "unresolved" && {
                id: "ignore",
                label: t("issues.ignore_forever"),
                icon: <BellOff aria-hidden />,
                onSelect: () => apply({ status: "ignored", ignore: { mode: "forever" } }, [r.id]),
              },
            writable &&
              r.status !== "unresolved" && {
                id: "reopen",
                label: t("issues.reopen"),
                icon: <RotateCcw aria-hidden />,
                onSelect: () => apply({ status: "unresolved" }, [r.id]),
              },
            writable &&
              r.assignee_id !== me.member.id && {
                id: "assign",
                label: t("issues.assign_me"),
                icon: <UserCheck aria-hidden />,
                onSelect: () => apply({ assignee: me.member.id }, [r.id]),
              },
          ]}
          toolbar={
            <FilterBar
              filters={filterDefs}
              className="flex-1"
              end={
                <>
                  <OptionMenu
                    label={t("issues.trend")}
                    value={trendPeriod}
                    options={[
                      { value: "24h", label: t("issues.period_24h") },
                      { value: "14d", label: t("issues.period_14d") },
                    ]}
                    onChange={(v) =>
                      void navigate({
                        search: parseIssueSearch({
                          ...search,
                          period: v === "14d" ? v : undefined,
                        }),
                      })
                    }
                  />
                  <OptionMenu
                    label={t("issues.sort")}
                    value={search.sort ?? "last_seen"}
                    options={SORTS.map((s) => ({
                      value: s,
                      label: t(`issues.sort_${s}` as MessageKey),
                    }))}
                    onChange={(v) =>
                      void navigate({
                        search: parseIssueSearch({
                          ...search,
                          sort: v === "last_seen" ? undefined : v,
                        }),
                      })
                    }
                  />
                </>
              }
            >
              <SearchBox search={search} />
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={filtered ? "no-results" : "first-run"}
              title={t("issues.empty")}
              description={t("issues.empty_body")}
              action={
                filtered && (
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() =>
                      void navigate({ search: search.status ? { status: search.status } : {} })
                    }
                  >
                    {t("filter.clear_all")}
                  </Button>
                )
              }
            />
          }
          paging={q}
          footer={
            q.isError && (
              <QueryError
                className=""
                error={q.error}
                retry={() => void (q.isFetchNextPageError ? q.fetchNextPage() : q.refetch())}
              />
            )
          }
        />
      )}
      {target && (
        <Confirm
          open={merging}
          onOpenChange={setMerging}
          title={t("issues.merge_title", { n: chosen.length })}
          description={t("issues.merge_body", { target: target.short_id })}
          action={t("issues.merge")}
          loading={merge.isPending}
          onConfirm={() =>
            merge.mutate({
              env_id: env.id,
              id: target.id,
              source_ids: chosen.filter((c) => c.id !== target.id).map((c) => c.id),
            })
          }
        />
      )}
    </div>
  );
}
