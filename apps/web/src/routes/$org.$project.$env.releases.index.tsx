// Releases (08 §2.5 `/releases`, 06 §2.7.3-§2.7.4): the project's releases (`releases.list`, version search, keyset
// pages) joined with this environment's release health over a day range (`release_health.get`: crash-free sessions
// and users, adoption, sessions) and the latest deploy here; a KPI strip sums the window over every release; create
// a release (`releases.create`).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { OptionMenu } from "@/components/filter-bar";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, KpiStripSkeleton, NoAccess, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tip } from "@/components/ui/tooltip";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatRate, type Release, type ReleaseHealth, type ReleaseHealthRow } from "@/lib/crashes";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export interface ReleaseSearch {
  query?: string;
  days?: 14 | 30 | 90;
}

export function parseReleaseSearch(s: Record<string, unknown>): ReleaseSearch {
  const days = Number(s.days);
  const out: ReleaseSearch = {
    query: typeof s.query === "string" && s.query && s.query.length <= 200 ? s.query : undefined,
    days: days === 14 || days === 30 || days === 90 ? days : undefined,
  };
  return Object.fromEntries(
    Object.entries(out).filter(([, v]) => v !== undefined),
  ) as ReleaseSearch;
}

export const Route = createFileRoute("/$org/$project/$env/releases/")({
  validateSearch: parseReleaseSearch,
  head: () => ({ meta: [{ title: `${t("releases.title")} · Ket` }] }),
  component: ReleasesPage,
});

/** `from` / `to` (UTC dates) of the last `days` days, today included. */
export function dayRange(days: number, now = new Date()) {
  const to = now.toISOString().slice(0, 10);
  const from = new Date(now.getTime() - (days - 1) * 86_400_000).toISOString().slice(0, 10);
  return { from, to };
}

/** Below 99 % crash-free is worth a look, below 95 % is bad (the usual mobile thresholds). */
export const rateTone = (r: number | null | undefined): Tone =>
  r == null ? "neutral" : r >= 0.99 ? "success" : r >= 0.95 ? "warning" : "error";

/** The window's totals over every release: crash-free sessions and users, sessions. */
export function healthTotals(rows: ReleaseHealthRow[]) {
  const sum = (k: keyof ReleaseHealthRow) => rows.reduce((a, r) => a + (Number(r[k]) || 0), 0);
  const sessions = sum("sessions");
  const users = sum("users");
  return {
    sessions,
    // shortcut: a user active in two releases counts twice; good enough for a headline, exact per release below
    users,
    crashFreeSessions: sessions ? 1 - sum("crashed_sessions") / sessions : null,
    crashFreeUsers: users ? 1 - sum("crashed_users") / users : null,
  };
}

function ReleasesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const [creating, setCreating] = useState(false);
  if (!can(project, "releases:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("releases.title")}
        actions={
          can(project, "releases:write") && (
            <Button onClick={() => setCreating(true)}>
              <Plus aria-hidden />
              {t("releases.new")}
            </Button>
          )
        }
      />
      <ReleaseTable search={search} />
      <CreateRelease open={creating} onOpenChange={setCreating} />
    </Page>
  );
}

function SearchBox({ search }: { search: ReleaseSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [query, setQuery] = useState(search.query ?? "");
  function submit(e: FormEvent) {
    e.preventDefault();
    void navigate({ search: parseReleaseSearch({ ...search, query: query.trim() }) });
  }
  return (
    <form aria-label={t("releases.search")} className="w-full max-w-xs" onSubmit={submit}>
      <Input
        type="search"
        size="sm"
        aria-label={t("releases.search")}
        placeholder={t("releases.search")}
        value={query}
        maxLength={200}
        onChange={(e) => setQuery(e.target.value)}
      />
    </form>
  );
}

function Rate({ r, approx }: { r: number | null | undefined; approx: string }) {
  if (r == null) return <span className="text-muted-foreground">—</span>;
  return (
    <span className="inline-flex items-center justify-end gap-1.5">
      <span aria-hidden className={`size-1.5 rounded-full ${DOT[rateTone(r)]}`} />
      {approx + formatRate(r)}
    </span>
  );
}

const DOT: Record<Tone, string> = {
  success: "bg-success",
  warning: "bg-warning",
  error: "bg-destructive",
  info: "bg-info",
  neutral: "bg-gray-600",
  brand: "bg-brand",
};

function ReleaseTable({ search }: { search: ReleaseSearch }) {
  const api = useApi();
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate({ from: Route.fullPath });
  const days = search.days ?? 7;
  const input = { project_id: project.id, query: search.query, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["releases.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ releases: Release[]; next: string | null }>(
        "releases.list",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const health = useOpQuery<ReleaseHealth>("release_health.get", {
    env_id: env.id,
    ...dayRange(days),
    limit: 200,
  });
  const byVersion = new Map((health.data?.releases ?? []).map((h) => [h.release, h]));
  const approx = health.data?.approximate ? "≈ " : "";
  const totals = healthTotals(health.data?.releases ?? []);
  const rows = q.data?.pages.flatMap((p) => p.releases);
  const pending = <span className="text-muted-foreground">…</span>;

  const columns: Column<Release>[] = [
    {
      id: "version",
      header: t("releases.version"),
      title: (r) => r.version,
      cell: (r) => (
        <span className="flex min-w-0 items-center gap-2">
          <Link
            to="/$org/$project/$env/releases/$version"
            params={{ ...params, version: r.version }}
            className="truncate font-medium text-mono outline-none hover:underline focus-visible:underline"
          >
            {r.version}
          </Link>
          {!r.semver && (
            <Tip label={t("releases.not_semver_help")}>
              <span className="shrink-0 font-normal text-meta text-muted-foreground">
                {t("releases.not_semver")}
              </span>
            </Tip>
          )}
        </span>
      ),
    },
    {
      id: "cfs",
      header: t("releases.crash_free_sessions"),
      numeric: true,
      cell: (r) =>
        health.isPending ? (
          pending
        ) : (
          <Rate r={byVersion.get(r.version)?.crash_free_sessions} approx={approx} />
        ),
    },
    {
      id: "cfu",
      header: t("releases.crash_free_users"),
      numeric: true,
      className: "max-lg:hidden",
      cell: (r) =>
        health.isPending ? (
          pending
        ) : (
          <Rate r={byVersion.get(r.version)?.crash_free_users} approx={approx} />
        ),
    },
    {
      id: "adoption",
      header: t("releases.adoption"),
      className: "w-40",
      cell: (r) => {
        const h = byVersion.get(r.version);
        if (!h) return <span className="text-muted-foreground">—</span>;
        const pct = Math.min(100, h.adoption * 100);
        return (
          <span className="flex items-center gap-2">
            <span aria-hidden className="h-1.5 w-20 overflow-hidden rounded-full bg-muted">
              <span className="block h-full bg-brand" style={{ width: `${pct}%` }} />
            </span>
            <span className="text-meta tabular-nums">{formatRate(h.adoption)}</span>
          </span>
        );
      },
    },
    {
      id: "sessions",
      header: t("releases.sessions"),
      numeric: true,
      cell: (r) => {
        const h = byVersion.get(r.version);
        return h ? formatNumber(h.sessions) : <span className="text-muted-foreground">—</span>;
      },
    },
    {
      id: "first_seen",
      header: t("releases.first_seen"),
      className: "whitespace-nowrap max-lg:hidden",
      cell: (r) => <Ago iso={r.first_seen_at} />,
    },
    {
      id: "deploy",
      header: t("releases.last_deploy"),
      className: "whitespace-nowrap",
      cell: (r) => {
        const deploy = r.deploys.find((d) => d.env_id === env.id);
        return deploy ? (
          <Ago iso={deploy.deployed_at} />
        ) : (
          <StatusBadge tone="neutral" label={t("releases.not_deployed")} />
        );
      },
    },
  ];

  return (
    <>
      {health.isPending ? (
        <KpiStripSkeleton count={3} />
      ) : health.isError ? (
        <QueryError error={health.error} retry={() => health.refetch()} className="" />
      ) : (
        <KpiStrip label={t("releases.health")}>
          <KpiCard
            label={t("releases.crash_free_sessions")}
            value={totals.crashFreeSessions}
            format={(n) => approx + formatRate(n)}
            exact={(n) => formatRate(n)}
            footer={
              <span className="text-meta text-muted-foreground">{t("releases.all_releases")}</span>
            }
          />
          <KpiCard
            label={t("releases.crash_free_users")}
            value={totals.crashFreeUsers}
            format={(n) => approx + formatRate(n)}
            exact={(n) => formatRate(n)}
            footer={
              <span className="text-meta text-muted-foreground">{t("releases.all_releases")}</span>
            }
          />
          <KpiCard
            label={t("releases.sessions")}
            value={totals.sessions}
            footer={
              <span className="text-meta text-muted-foreground">
                {t("releases.in_window", { n: days })}
              </span>
            }
          />
        </KpiStrip>
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="releases"
          label={t("releases.title")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={(r) =>
            void navigate({
              to: "/$org/$project/$env/releases/$version",
              params: { ...params, version: r.version },
            })
          }
          toolbar={
            <>
              <SearchBox key={search.query ?? ""} search={search} />
              <div className="ms-auto">
                <OptionMenu
                  label={t("releases.window")}
                  value={String(days)}
                  options={[7, 14, 30, 90].map((d) => ({
                    value: String(d),
                    label: t("issues.last_days", { n: d }),
                  }))}
                  onChange={(v) =>
                    void navigate({
                      search: parseReleaseSearch({
                        ...search,
                        days: v === "7" ? undefined : Number(v),
                      }),
                    })
                  }
                />
              </div>
            </>
          }
          empty={
            <EmptyState
              variant={search.query ? "no-results" : "first-run"}
              title={t("releases.empty")}
              description={t("releases.empty_body")}
            />
          }
          footer={
            <>
              {q.isError && (
                <QueryError error={q.error} retry={() => void q.fetchNextPage()} className="" />
              )}
              {q.hasNextPage && (
                <div>
                  <Button
                    variant="outline"
                    size="sm"
                    loading={q.isFetchingNextPage}
                    onClick={() => void q.fetchNextPage()}
                  >
                    {t("crashes.load_more")}
                  </Button>
                </div>
              )}
            </>
          }
        />
      )}
    </>
  );
}

function CreateRelease({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [version, setVersion] = useState("");
  const create = useOpMutation<Release>("releases.create", {
    onSuccess: (r) => {
      onOpenChange(false);
      setVersion("");
      toast.success(t("releases.created"));
      void navigate({
        to: "/$org/$project/$env/releases/$version",
        params: { ...params, version: r.version },
      });
    },
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (version.trim()) create.mutate({ project_id: project.id, version: version.trim() });
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("releases.new")}</DialogTitle>
            <DialogDescription>{t("releases.new_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("releases.version")}</FieldLabel>
              <Input
                required
                maxLength={200}
                value={version}
                placeholder={t("crashes.release_placeholder")}
                onChange={(e) => setVersion(e.target.value)}
                autoFocus
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={create.isPending}>
              {t("releases.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
