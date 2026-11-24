// Crash issues (08 §2.5 `/issues`, 06 §2.7): `issues.list` (filters, the `is:` / `release:` / `tag:` search, sort) in
// the URL, keyset "Load more", a frequency sparkline per row (`issues.trends`, 24 h or 14 d), priority 1..5, and
// bulk resolve / ignore / reopen / assign (`issues.bulk_update`) and merge (`issues.merge`).
import { useInfiniteQuery, useQueries } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Bug, GitMerge, ListTree, Search, UserCheck } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Sparkline } from "@/components/charts/sparkline";
import { assigneeLabel, useMemberNames } from "@/components/crashes/assignee";
import { IssueBadges, type IssueChanges, StatusActions } from "@/components/crashes/issue-parts";
import { Choice, Confirm, PageHeader } from "@/components/data/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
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
import { opQuery, useApi, useOpMutation } from "@/lib/api";
import {
  type Issue,
  type IssuePage,
  LEVELS,
  levelVariant,
  SORTS,
  STATUSES,
  SUBSTATUSES,
  type Trends,
} from "@/lib/crashes";
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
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
const ANY = "any";

function IssuesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  if (!can(project, "issues:read")) return <NoAccess />;
  return (
    <div className="flex flex-col gap-4 p-6">
      <PageHeader
        title={t("issues.title")}
        description={t("issues.subtitle")}
        actions={
          can(project, "crashes:read") && (
            <Button
              variant="outline"
              render={<Link to="/$org/$project/$env/crashes" params={params} />}
            >
              <ListTree aria-hidden />
              {t("issues.all_occurrences")}
            </Button>
          )
        }
      />
      {/* remount on URL change so the form shows what is applied */}
      <Filters key={JSON.stringify(search)} search={search} />
      <IssueTable search={search} />
    </div>
  );
}

function Filters({ search }: { search: IssueSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [query, setQuery] = useState(search.query ?? "");
  const [release, setRelease] = useState(search.release ?? "");
  const go = (patch: Partial<Record<keyof IssueSearch, unknown>>) =>
    void navigate({ search: parseIssueSearch({ ...search, ...patch }) });

  function submit(e: FormEvent) {
    e.preventDefault();
    go({ query: query.trim(), release: release.trim() });
  }

  const opts = (all: readonly string[], prefix: string, anyLabel: MessageKey) => [
    { value: ANY, label: t(anyLabel) },
    ...all.map((v) => ({ value: v, label: t(`${prefix}${v}` as MessageKey) })),
  ];

  return (
    <div className="flex flex-col gap-3">
      <form aria-label={t("issues.search")} className="flex gap-2" onSubmit={submit}>
        <Input
          aria-label={t("issues.search")}
          className="max-w-2xl font-mono"
          value={query}
          maxLength={500}
          placeholder={t("issues.search_placeholder")}
          onChange={(e) => setQuery(e.target.value)}
        />
        <Field className="w-44">
          <Input
            aria-label={t("crashes.release")}
            value={release}
            maxLength={200}
            placeholder={t("crashes.release_placeholder")}
            onChange={(e) => setRelease(e.target.value)}
          />
        </Field>
        <Button type="submit" variant="outline">
          <Search aria-hidden />
          {t("issues.search_go")}
        </Button>
      </form>
      <fieldset className="flex flex-wrap items-end gap-3">
        <legend className="sr-only">{t("crashes.filters")}</legend>
        <Field>
          <FieldLabel>{t("issues.status")}</FieldLabel>
          <Choice
            label={t("issues.status")}
            value={search.status ?? "unresolved"}
            options={STATUSES.map((s) => ({
              value: s,
              label: t(`issues.status_${s}` as MessageKey),
            }))}
            onChange={(v) => go({ status: v === "unresolved" ? undefined : v })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("issues.substatus")}</FieldLabel>
          <Choice
            label={t("issues.substatus")}
            value={search.substatus ?? ANY}
            options={opts(SUBSTATUSES, "issues.substatus_", "issues.any")}
            onChange={(v) => go({ substatus: v === ANY ? undefined : v })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("crashes.level")}</FieldLabel>
          <Choice
            label={t("crashes.level")}
            value={search.level ?? ANY}
            options={[
              { value: ANY, label: t("crashes.all_levels") },
              ...LEVELS.map((l) => ({ value: l, label: l })),
            ]}
            onChange={(v) => go({ level: v === ANY ? undefined : v })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("issues.assignee")}</FieldLabel>
          <Choice
            label={t("issues.assignee")}
            value={search.assignee ?? ANY}
            options={[
              { value: ANY, label: t("issues.anyone") },
              { value: "me", label: t("issues.assigned_me") },
              { value: "none", label: t("issues.unassigned") },
              ...(search.assignee && !["me", "none"].includes(search.assignee)
                ? [{ value: search.assignee, label: search.assignee }]
                : []),
            ]}
            onChange={(v) => go({ assignee: v === ANY ? undefined : v })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("issues.priority")}</FieldLabel>
          <Choice
            label={t("issues.priority")}
            value={String(search.priority_min ?? ANY)}
            options={[
              { value: ANY, label: t("issues.any_priority") },
              ...[5, 4, 3, 2].map((p) => ({
                value: String(p),
                label: t("issues.priority_min", { n: p }),
              })),
            ]}
            onChange={(v) => go({ priority_min: v === ANY ? undefined : Number(v) })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("issues.sort")}</FieldLabel>
          <Choice
            label={t("issues.sort")}
            value={search.sort ?? "last_seen"}
            options={SORTS.map((s) => ({ value: s, label: t(`issues.sort_${s}` as MessageKey) }))}
            onChange={(v) => go({ sort: v === "last_seen" ? undefined : v })}
          />
        </Field>
        <Field>
          <FieldLabel>{t("issues.trend")}</FieldLabel>
          <Choice
            label={t("issues.trend")}
            value={search.period ?? "24h"}
            options={[
              { value: "24h", label: t("issues.period_24h") },
              { value: "14d", label: t("issues.period_14d") },
            ]}
            onChange={(v) => go({ period: v === "14d" ? v : undefined })}
          />
        </Field>
        <Button variant="ghost" onClick={() => void navigate({ search: {} })}>
          {t("crashes.reset")}
        </Button>
      </fieldset>
    </div>
  );
}

function IssueTable({ search }: { search: IssueSearch }) {
  const api = useApi();
  const { env, org, me, project } = Route.useRouteContext();
  const params = Route.useParams();
  const { period, ...filters } = search;
  const input = { env_id: env.id, ...filters, limit: PAGE };
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [merging, setMerging] = useState(false);
  const names = useMemberNames(org);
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

  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  const rows = pages.flatMap((p) => p.issues);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Bug aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("issues.empty")}</EmptyTitle>
          <EmptyDescription>{t("issues.empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );

  const chosen = rows.filter((r) => selected.has(r.id));
  const all = chosen.length === rows.length;
  const toggle = (id: string, on: boolean) =>
    setSelected((s) => {
      const n = new Set(s);
      if (on) n.add(id);
      else n.delete(id);
      return n;
    });
  const apply = (changes: IssueChanges) =>
    bulk.mutate({ env_id: env.id, ids: chosen.map((r) => r.id), ...changes });
  // the busiest issue keeps its id; the others fold into it
  const target = [...chosen].sort((a, b) => b.times_seen - a.times_seen)[0];

  return (
    <>
      {writable && chosen.length > 0 && (
        <section
          aria-label={t("issues.bulk")}
          className="sticky top-0 z-10 flex flex-wrap items-center gap-2 rounded-lg border bg-background p-2 shadow-xs"
        >
          <span className="px-1 text-sm tabular-nums" aria-live="polite">
            {t("issues.selected", { n: formatNumber(chosen.length) })}
          </span>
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
          <Button size="sm" variant="ghost" onClick={() => setSelected(new Set())}>
            {t("issues.clear_selection")}
          </Button>
        </section>
      )}
      <Table aria-label={t("issues.title")}>
        <TableHeader>
          <TableRow>
            {writable && (
              <TableHead className="w-8">
                <Checkbox
                  aria-label={t("issues.select_all")}
                  checked={all}
                  indeterminate={chosen.length > 0 && !all}
                  onCheckedChange={(on) =>
                    setSelected(on ? new Set(rows.map((r) => r.id)) : new Set())
                  }
                />
              </TableHead>
            )}
            <TableHead>{t("issues.issue")}</TableHead>
            <TableHead>{t("issues.trend")}</TableHead>
            <TableHead className="text-end">{t("issues.events")}</TableHead>
            <TableHead>{t("issues.last_seen")}</TableHead>
            <TableHead>{t("issues.first_seen")}</TableHead>
            <TableHead>{t("issues.assignee")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r) => (
            <IssueRow
              key={r.id}
              r={r}
              params={params}
              counts={counts.get(r.id)}
              period={period ?? "24h"}
              assignee={assigneeLabel(r.assignee_id, me.member.id, names)}
              selectable={writable}
              selected={selected.has(r.id)}
              onSelect={(on) => toggle(r.id, on)}
            />
          ))}
        </TableBody>
      </Table>
      {q.isError && (
        <QueryError
          error={q.error}
          retry={() => void (q.isFetchNextPageError ? q.fetchNextPage() : q.refetch())}
        />
      )}
      <div className="flex items-center gap-3">
        <span className="text-muted-foreground text-sm" aria-live="polite">
          {t("crashes.loaded", { n: formatNumber(rows.length) })}
        </span>
        {q.hasNextPage && (
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("crashes.load_more")}
          </Button>
        )}
      </div>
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
    </>
  );
}

function IssueRow({
  r,
  params,
  counts,
  period,
  assignee,
  selectable,
  selected,
  onSelect,
}: {
  r: Issue;
  params: { org: string; project: string; env: string };
  counts: number[] | undefined;
  period: "24h" | "14d";
  assignee: string | null;
  selectable: boolean;
  selected: boolean;
  onSelect: (on: boolean) => void;
}) {
  const total = counts?.reduce((a, b) => a + b, 0) ?? 0;
  return (
    <TableRow data-state={selected ? "selected" : undefined}>
      {selectable && (
        <TableCell>
          <Checkbox
            aria-label={t("issues.select", { id: r.short_id })}
            checked={selected}
            onCheckedChange={(on) => onSelect(on === true)}
          />
        </TableCell>
      )}
      <TableCell className="max-w-xl">
        <div className="flex min-w-0 flex-col gap-1">
          <Link
            to="/$org/$project/$env/issues/$issueId"
            params={{ ...params, issueId: r.id }}
            className="truncate font-medium underline-offset-2 hover:underline focus-visible:underline"
          >
            {r.title}
          </Link>
          <span className="flex min-w-0 flex-wrap items-center gap-1.5 text-muted-foreground text-xs">
            <span className="font-mono">{r.short_id}</span>
            <Badge variant={levelVariant(r.level)} size="sm">
              {r.level}
            </Badge>
            <IssueBadges issue={r} />
            {r.culprit && (
              <span className="min-w-0 truncate font-mono" title={r.culprit}>
                {r.culprit}
              </span>
            )}
          </span>
        </div>
      </TableCell>
      <TableCell>
        {counts ? (
          <Sparkline
            values={counts}
            label={t(period === "14d" ? "issues.trend_label_14d" : "issues.trend_label_24h", {
              n: formatNumber(total),
            })}
          />
        ) : (
          <Skeleton className="h-6 w-24" />
        )}
      </TableCell>
      <TableCell className="text-end tabular-nums">{formatNumber(r.times_seen)}</TableCell>
      <TableCell className="whitespace-nowrap">
        <time dateTime={r.last_seen_at} title={r.last_seen_at}>
          {formatAgo(r.last_seen_at)}
        </time>
      </TableCell>
      <TableCell className="whitespace-nowrap">
        <time dateTime={r.first_seen_at} title={r.first_seen_at}>
          {formatAgo(r.first_seen_at)}
        </time>
        {r.first_release && (
          <span className="block font-mono text-muted-foreground text-xs">{r.first_release}</span>
        )}
      </TableCell>
      <TableCell className="text-sm">
        {assignee ?? <span className="text-muted-foreground">{t("issues.unassigned")}</span>}
      </TableCell>
    </TableRow>
  );
}
