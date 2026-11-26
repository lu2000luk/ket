// Crash occurrences (08 §2.5 Reliability, §2.3 server mode): `crashes.list` newest first, keyset pages, filters as
// URL chips (level, platform, a time window, a release typed in). The Reliability index is `/issues` (#103); this
// raw list stays for ungrouped browsing.

import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Layers, Settings2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { levelTone } from "@/components/crashes/occurrence-view";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { FilterBar, type FilterDef, isRange, RANGES, rangeBounds } from "@/components/filter-bar";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useApi } from "@/lib/api";
import { type CrashPage, LEVELS, type Occurrence, PLATFORMS, title } from "@/lib/crashes";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export interface CrashSearch {
  level?: string;
  platform?: string;
  release?: string;
  range?: string;
  from?: string;
  to?: string;
}

/** History state the list leaves on links to a crash, read back by its "All crashes" link. */
export interface ListState {
  crashList?: CrashSearch;
}

const str = (v: unknown, max: number) =>
  typeof v === "string" && v !== "" && v.length <= max ? v : undefined;
const iso = (v: unknown) => {
  const s = str(v, 40);
  return s && !Number.isNaN(Date.parse(s)) ? s : undefined;
};

export function parseCrashSearch(s: Record<string, unknown>): CrashSearch {
  const out: CrashSearch = {
    level: LEVELS.find((l) => l === s.level),
    platform: str(s.platform, 64),
    release: str(s.release, 200),
    range: isRange(s.range) ? s.range : undefined,
    from: iso(s.from),
    to: iso(s.to),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

/** The Op input of a search: a preset window becomes `from`; explicit from/to (links) win. */
export function crashInput(envId: string, s: CrashSearch) {
  const { range, ...rest } = s;
  return {
    env_id: envId,
    ...(range && isRange(range) && !s.from ? { from: rangeBounds(range).from } : {}),
    ...rest,
    limit: PAGE,
  };
}

export const Route = createFileRoute("/$org/$project/$env/crashes/")({
  validateSearch: parseCrashSearch,
  head: () => ({ meta: [{ title: `${t("crashes.title")} · Ket` }] }),
  component: CrashesPage,
});

const PAGE = 50;

function CrashesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("crashes.title")}
        description={t("crashes.subtitle")}
        actions={
          <>
            <Button
              variant="ghost"
              render={<Link to="/$org/$project/$env/settings/crashes" params={params} />}
            >
              <Settings2 aria-hidden />
              {t("crashes.settings")}
            </Button>
            {can(project, "issues:read") && (
              <Button
                variant="outline"
                render={<Link to="/$org/$project/$env/issues" params={params} />}
              >
                <Layers aria-hidden />
                {t("crashes.issues")}
              </Button>
            )}
          </>
        }
      />
      <CrashTable search={search} />
    </Page>
  );
}

function ReleaseBox({ search }: { search: CrashSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [release, setRelease] = useState(search.release ?? "");
  function submit(e: FormEvent) {
    e.preventDefault();
    void navigate({ search: parseCrashSearch({ ...search, release: release.trim() }) });
  }
  return (
    <form aria-label={t("crashes.filters")} className="w-48" onSubmit={submit}>
      <Input
        aria-label={t("crashes.release")}
        size="sm"
        className="font-mono"
        value={release}
        maxLength={200}
        placeholder={t("crashes.release_filter")}
        onChange={(e) => setRelease(e.target.value)}
      />
    </form>
  );
}

function CrashTable({ search }: { search: CrashSearch }) {
  const api = useApi();
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate({ from: Route.fullPath });
  const input = crashInput(env.id, search);
  const q = useInfiniteQuery({
    queryKey: ["crashes.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<CrashPage>("crashes.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    // live data (08 §2.6)
    staleTime: 0,
    // a focus refetch would re-run every loaded page, one ClickHouse query each
    refetchOnWindowFocus: false,
  });

  const filters: FilterDef[] = [
    {
      key: "level",
      label: t("crashes.level"),
      options: LEVELS.map((l) => ({ value: l, label: l })),
    },
    {
      key: "platform",
      label: t("crashes.platform"),
      options: [
        ...PLATFORMS.map((p) => ({ value: p, label: p })),
        // a link may carry a platform the list does not know (free text in the URL)
        ...(search.platform && !(PLATFORMS as readonly string[]).includes(search.platform)
          ? [{ value: search.platform, label: search.platform }]
          : []),
      ],
    },
    {
      key: "range",
      label: t("crashes.window"),
      options: RANGES.map((r) => ({ value: r, label: t(`range.${r}`) })),
    },
    ...(search.release
      ? [
          {
            key: "release",
            label: t("crashes.release"),
            options: [{ value: search.release, label: search.release }],
          },
        ]
      : []),
    ...(["from", "to"] as const).flatMap((k) =>
      search[k]
        ? [
            {
              key: k,
              label: t(`crashes.${k}`),
              options: [{ value: String(search[k]), label: formatDateTime(String(search[k])) }],
            },
          ]
        : [],
    ),
  ];

  const rows = q.data?.pages.flatMap((p) => p.occurrences);
  const open = (r: Occurrence) =>
    void navigate({
      to: "/$org/$project/$env/crashes/$crashId",
      params: { ...params, crashId: r.id },
      state: (prev) => ({ ...prev, crashList: search }) as typeof prev,
    });

  const columns: Column<Occurrence>[] = [
    {
      id: "exception",
      header: t("crashes.exception"),
      title: (r) => title(r),
      cell: (r) => (
        <span className="flex min-w-0 flex-col gap-0.5 py-1.5">
          <Link
            to="/$org/$project/$env/crashes/$crashId"
            params={{ ...params, crashId: r.id }}
            state={(prev) => ({ ...prev, crashList: search }) as typeof prev}
            className="truncate font-medium outline-none hover:underline focus-visible:underline"
          >
            {title(r)}
          </Link>
          <span className="flex min-w-0 items-center gap-2 font-normal text-meta text-muted-foreground">
            <StatusBadge tone={levelTone(r.level)} label={r.level} />
            {!r.handled && <StatusBadge tone="error" label={t("crashes.unhandled")} />}
            <span className="truncate">{r.platform}</span>
          </span>
        </span>
      ),
    },
    {
      id: "time",
      header: t("crashes.time"),
      className: "whitespace-nowrap",
      cell: (r) => <Ago iso={r.ts} />,
    },
    {
      id: "release",
      header: t("crashes.release"),
      title: (r) => r.release,
      cell: (r) => <span className="text-mono">{r.release}</span>,
    },
    {
      id: "os",
      header: t("crashes.os"),
      cell: (r) => [r.os, r.os_version].filter(Boolean).join(" "),
    },
    {
      id: "device",
      header: t("crashes.device"),
      defaultHidden: true,
      cell: (r) => r.device_model,
    },
    {
      id: "user",
      header: t("crashes.user"),
      title: (r) => r.distinct_id ?? undefined,
      cell: (r) =>
        r.distinct_id ? (
          <span className="text-mono">{r.distinct_id}</span>
        ) : (
          <span className="text-muted-foreground">{t("crashes.hidden")}</span>
        ),
    },
  ];

  const filtered = Object.keys(search).length > 0;
  return (
    <>
      {/* a failed next page or refetch keeps the rows already loaded (error shown under them) */}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="crashes"
          label={t("crashes.title")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={open}
          toolbar={
            <FilterBar filters={filters} className="flex-1">
              <ReleaseBox key={search.release ?? ""} search={search} />
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={filtered ? "no-results" : "first-run"}
              title={t("crashes.empty")}
              description={t("crashes.empty_body")}
              action={
                filtered && (
                  <Button variant="outline" size="sm" onClick={() => void navigate({ search: {} })}>
                    {t("filter.clear_all")}
                  </Button>
                )
              }
            />
          }
          footer={
            <>
              {q.isError && (
                <QueryError
                  className=""
                  error={q.error}
                  retry={() => void (q.isFetchNextPageError ? q.fetchNextPage() : q.refetch())}
                />
              )}
              {rows && rows.length > 0 && (
                <div className="flex items-center gap-3">
                  <span className="text-meta text-muted-foreground tabular-nums" aria-live="polite">
                    {t("crashes.loaded", { n: formatNumber(rows.length) })}
                  </span>
                  {q.hasNextPage && (
                    <Button
                      variant="outline"
                      size="sm"
                      loading={q.isFetchingNextPage}
                      onClick={() => void q.fetchNextPage()}
                    >
                      {t("crashes.load_more")}
                    </Button>
                  )}
                </div>
              )}
            </>
          }
        />
      )}
    </>
  );
}
