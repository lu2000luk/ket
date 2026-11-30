// One crash issue (08 §2.5 `/issues/$issueId`, 06 §2.7), Sentry-like: the title with the state actions, a KPI
// strip and the hourly chart (`issues.get`), then the main column (latest event through <OccurrenceMain>, its events
// from `crashes.list` issue_id, activity and comments from `issues.activities` / `issues.comment`) and the facts
// sidebar: assignee, priority override (`issues.update`), first/last seen, the tag distribution (`issues.tags`),
// tracker links (`issues.link`), the environment's alert rules (`crash_alert_rules.list`) and merged issues.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { BellRing, ExternalLink, Link2, MessageSquare, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { fmtBucket } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { AssigneePicker, assigneeLabel, useMemberNames } from "@/components/crashes/assignee";
import {
  type IssueChanges,
  PriorityBadge,
  StateBadge,
  StatusActions,
  stateNote,
} from "@/components/crashes/issue-parts";
import {
  levelTone,
  OccurrenceFacts,
  OccurrenceMain,
  OccurrenceMeta,
} from "@/components/crashes/occurrence-view";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, AsideSection, DetailLayout, Facts, Mono } from "@/components/detail";
import { OptionMenu } from "@/components/filter-bar";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { MemberAvatar } from "@/components/member-avatar";
import { Page, PageHeader, Panel } from "@/components/page";
import { EmptyState, ListSkeleton, NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ApiError, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  type Activity,
  type AlertRule,
  type CrashPage,
  type IssueDetail,
  type IssueStats,
  type Occurrence,
  type OccurrenceDetail,
  type TagDistribution,
  title,
} from "@/lib/crashes";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/issues/$issueId/")({
  head: () => ({ meta: [{ title: `${t("issues.title")} · Ket` }] }),
  component: IssuePage,
});

function IssuePage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "issues:read")) return <NoAccess />;
  return <IssueView />;
}

/** 24 hourly buckets ending with the current hour; hours without occurrences are 0. */
export function denseHourly(hourly: IssueStats["hourly"], now = Date.now()) {
  const hour = 3_600_000;
  const last = Math.floor(now / hour) * hour;
  const by = new Map(hourly.map((h) => [new Date(h.hour).getTime(), h.occurrences]));
  return Array.from({ length: 24 }, (_, i) => {
    const x = last - (23 - i) * hour;
    return { x, y: by.get(x) ?? 0 };
  });
}

function IssueView() {
  const { env, project, org, me } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<IssueDetail>("issues.get", { env_id: env.id, id: params.issueId });
  const names = useMemberNames(org);
  const writable = can(project, "issues:write");
  const update = useOpMutation<unknown>("issues.update", {
    onSuccess: () => toast.success(t("issues.updated")),
    onError: (e) => toast.error(e),
  });
  const change = (c: IssueChanges) => update.mutate({ env_id: env.id, id: params.issueId, ...c });
  const base = `/${params.org}/${params.project}/${params.env}/issues`;
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <Page>
        <PageHeader
          breadcrumb={[{ label: t("issues.title"), href: base }, { label: params.issueId }]}
          title={t("issues.issue")}
        />
        <QueryError
          className=""
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </Page>
    );
  const i = q.data;
  const note = stateNote(i);
  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("issues.title"), href: base }, { label: i.short_id }]}
        title={i.title}
        meta={
          <>
            <span className="text-mono">{i.short_id}</span>
            <StatusBadge tone={levelTone(i.level)} label={i.level} />
            <StateBadge issue={i} />
            <PriorityBadge issue={i} />
            {i.overflow && <StatusBadge tone="warning" label={t("issues.overflow")} />}
            {note && <span>{note}</span>}
          </>
        }
        actions={
          writable && (
            <StatusActions status={i.status} onChange={change} pending={update.isPending} />
          )
        }
      >
        {i.culprit && (
          <p className="break-all text-mono text-muted-foreground" title={i.culprit}>
            {i.culprit}
          </p>
        )}
        {i.merged_into_id && (
          <p className="text-body">
            {t("issues.merged_into")}{" "}
            <Link
              to="/$org/$project/$env/issues/$issueId"
              params={{ ...params, issueId: i.merged_into_id }}
              className="text-mono underline-offset-2 hover:underline"
            >
              {i.merged_into_id}
            </Link>
          </p>
        )}
      </PageHeader>
      <Stats i={i} />
      <DetailLayout
        asideLabel={t("issues.details")}
        aside={
          <>
            <AsideSection title={t("issues.assignee")}>
              <p className="text-body">
                {assigneeLabel(i.assignee_id, me.member.id, names) ?? (
                  <span className="text-muted-foreground">{t("issues.unassigned")}</span>
                )}
              </p>
              {writable && (
                <AssigneePicker
                  org={org}
                  meId={me.member.id}
                  current={i.assignee_id}
                  pending={update.isPending}
                  onAssign={(assignee) => change({ assignee })}
                />
              )}
            </AsideSection>
            <AsideSection title={t("issues.priority")}>
              {writable ? (
                <Choice
                  className="w-full"
                  label={t("issues.priority")}
                  value={i.priority_override == null ? "auto" : String(i.priority_override)}
                  options={[
                    { value: "auto", label: t("issues.priority_auto_n", { n: i.priority_auto }) },
                    ...[5, 4, 3, 2, 1].map((p) => ({
                      value: String(p),
                      label: t(`issues.priority_label_${p}` as MessageKey),
                    })),
                  ]}
                  onChange={(v) => change({ priority_override: v === "auto" ? null : Number(v) })}
                />
              ) : (
                <PriorityBadge issue={i} />
              )}
              <p className="text-meta text-muted-foreground">
                {t("issues.priority_explain", { auto: i.priority_auto })}
              </p>
            </AsideSection>
            <AsideSection title={t("issues.facts")}>
              <Facts
                label={t("issues.facts")}
                rows={[
                  [
                    t("issues.first_seen"),
                    <SeenAt key="f" at={i.first_seen_at} release={i.first_release} />,
                  ],
                  [
                    t("issues.last_seen"),
                    <SeenAt key="l" at={i.last_seen_at} release={i.last_release} />,
                  ],
                  [t("crashes.platform"), i.platform],
                  [t("issues.regressed_at"), i.regressed_at && <Ago iso={i.regressed_at} />],
                  [t("issues.resolved_at"), i.resolved_at && <Ago iso={i.resolved_at} />],
                  [t("crashes.fingerprint"), <Mono key="fp">{i.fingerprint}</Mono>],
                ]}
              />
            </AsideSection>
            <Tags />
            <Links i={i} writable={writable} />
            <AlertRules />
            {i.merged_ids.length > 0 && (
              <AsideSection title={t("issues.merged_ids")}>
                <ul className="flex flex-col gap-1 text-mono">
                  {i.merged_ids.map((m) => (
                    <li key={m}>{m}</li>
                  ))}
                </ul>
              </AsideSection>
            )}
          </>
        }
      >
        <Tabs defaultValue="latest" className="min-w-0 gap-6">
          <TabsList className="max-w-full overflow-x-auto">
            <TabsTab value="latest">{t("issues.latest")}</TabsTab>
            <TabsTab value="events">{t("issues.events")}</TabsTab>
            <TabsTab value="activity">{t("issues.activity")}</TabsTab>
          </TabsList>
          <TabsPanel value="latest" className="flex flex-col gap-8">
            {i.stats?.latest_id ? (
              <Latest id={i.stats.latest_id} />
            ) : (
              <EmptyState variant="no-results" title={t("issues.no_latest")} />
            )}
          </TabsPanel>
          <TabsPanel value="events">
            <Events />
          </TabsPanel>
          <TabsPanel value="activity">
            <ActivityLog writable={writable} names={names} meId={me.member.id} org={org} />
          </TabsPanel>
        </Tabs>
      </DetailLayout>
    </Page>
  );
}

function SeenAt({ at, release }: { at: string; release: string | null }) {
  return (
    <span className="flex min-w-0 flex-col">
      <Ago iso={at} />
      {release && <Mono className="text-muted-foreground">{release}</Mono>}
    </span>
  );
}

function Stats({ i }: { i: IssueDetail }) {
  const { project } = Route.useRouteContext();
  const s = i.stats;
  const points = s ? denseHourly(s.hourly) : [];
  const cols: Columns = {
    xs: points.map((p) => p.x / 1000),
    ys: [points.map((p) => p.y)],
    labels: [t("issues.events")],
  };
  const hourly = points.map((p) => p.y);
  return (
    <section className="flex flex-col gap-4" aria-label={t("issues.stats")}>
      <KpiStrip label={t("issues.stats")}>
        <KpiCard
          label={t("issues.events")}
          value={s ? s.occurrences : i.times_seen}
          format={(n) => (s ? formatNumber(n) : `≈ ${formatNumber(n)}`)}
        />
        <KpiCard label={t("issues.users")} value={s?.users} />
        <KpiCard label={t("issues.events_24h")} value={s?.occurrences_24h} series={hourly} />
        <KpiCard label={t("issues.users_24h")} value={s?.users_24h} />
      </KpiStrip>
      <Panel className="p-4">
        {s ? (
          <ChartFrame
            label={t("issues.hourly")}
            title={t("issues.hourly")}
            timeZone={project.timezone}
            summary={t("issues.hourly_summary", { n: formatNumber(s.occurrences_24h) })}
            csv={() => ({
              columns: [t("crashes.time"), t("issues.events")],
              rows: points.map((p) => [new Date(p.x).toISOString(), p.y]),
            })}
            table={() => (
              <DataTable
                caption={t("issues.hourly")}
                columns={[t("crashes.time"), t("issues.events")]}
                rows={points.map((p) => [fmtBucket(p.x / 1000, "hour", project.timezone), p.y])}
              />
            )}
          >
            {(describedBy) => (
              <TimeSeries
                cols={cols}
                mode="bar"
                height={140}
                interval="hour"
                timeZone={project.timezone}
                label={t("issues.hourly")}
                describedBy={describedBy}
              />
            )}
          </ChartFrame>
        ) : (
          <p className="text-body text-muted-foreground">{t("issues.stats_unavailable")}</p>
        )}
      </Panel>
    </section>
  );
}

function Latest({ id }: { id: string }) {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<OccurrenceDetail>(
    "crashes.get",
    { env_id: env.id, id },
    { enabled: can(project, "crashes:read") },
  );
  if (!can(project, "crashes:read"))
    return <p className="text-body text-muted-foreground">{t("issues.no_crash_read")}</p>;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const c = q.data;
  return (
    <>
      <Panel className="flex flex-col gap-4 p-4">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div className="flex min-w-0 flex-col gap-1">
            <h2 className="break-words font-semibold text-body">{title(c)}</h2>
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground">
              <OccurrenceMeta c={c} />
            </div>
          </div>
          <Button
            variant="outline"
            size="sm"
            render={
              <Link
                to="/$org/$project/$env/issues/$issueId/occurrences/$crashId"
                params={{ ...params, crashId: id }}
              />
            }
          >
            {t("issues.open_event")}
          </Button>
        </div>
        <OccurrenceFacts c={c} compact />
      </Panel>
      <OccurrenceMain c={c} envId={env.id} projectId={project.id} />
    </>
  );
}

function Events() {
  const api = useApi();
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const input = { env_id: env.id, issue_id: params.issueId, limit: 50 };
  const readable = can(project, "crashes:read");
  const q = useInfiniteQuery({
    queryKey: ["crashes.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<CrashPage>("crashes.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    enabled: readable,
    refetchOnWindowFocus: false,
  });
  if (!readable)
    return <p className="text-body text-muted-foreground">{t("issues.no_crash_read")}</p>;
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  const rows = q.data?.pages.flatMap((p) => p.occurrences);
  const columns: Column<Occurrence>[] = [
    {
      id: "event",
      header: t("crashes.exception"),
      title: (r) => title(r),
      cell: (r) => (
        <Link
          to="/$org/$project/$env/issues/$issueId/occurrences/$crashId"
          params={{ ...params, crashId: r.id }}
          className="outline-none hover:underline focus-visible:underline"
        >
          {title(r)}
        </Link>
      ),
    },
    { id: "time", header: t("crashes.time"), cell: (r) => <Ago iso={r.ts} /> },
    {
      id: "release",
      header: t("crashes.release"),
      cell: (r) => <span className="text-mono">{r.release}</span>,
    },
    {
      id: "os",
      header: t("crashes.os"),
      cell: (r) => [r.os, r.os_version].filter(Boolean).join(" "),
    },
    {
      id: "user",
      header: t("crashes.user"),
      cell: (r) =>
        r.distinct_id ? (
          <span className="text-mono">{r.distinct_id}</span>
        ) : (
          <span className="text-muted-foreground">{t("crashes.hidden")}</span>
        ),
    },
  ];
  return (
    <DataGrid
      id="issue-events"
      label={t("issues.events")}
      columns={columns}
      rows={rows}
      rowKey={(r) => r.id}
      loading={q.isPending}
      onOpen={(r) =>
        void navigate({
          to: "/$org/$project/$env/issues/$issueId/occurrences/$crashId",
          params: { ...params, crashId: r.id },
        })
      }
      empty={<EmptyState variant="no-results" title={t("issues.no_events")} />}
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
  );
}

function Tags() {
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const [days, setDays] = useState("30");
  const q = useOpQuery<TagDistribution>("issues.tags", {
    env_id: env.id,
    id: params.issueId,
    days: Number(days),
  });
  return (
    <AsideSection
      title={t("crashes.tags")}
      actions={
        <OptionMenu
          label={t("issues.window")}
          value={days}
          options={["7", "30", "90"].map((d) => ({
            value: d,
            label: t("issues.last_days", { n: d }),
          }))}
          onChange={setDays}
        />
      }
    >
      {q.isPending ? (
        <ListSkeleton rows={4} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.data.tags.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("issues.no_tags")}</p>
      ) : (
        <div className="flex flex-col gap-4">
          {q.data.tags.map((tag) => (
            <section key={tag.key} aria-label={tag.key} className="flex min-w-0 flex-col gap-1.5">
              <h3 className="text-mono">{tag.key}</h3>
              <ul className="flex flex-col gap-1">
                {tag.values.map((v) => {
                  const share = q.data.total ? (v.count / q.data.total) * 100 : 0;
                  const pct = `${Number(share.toFixed(share < 10 ? 1 : 0))} %`;
                  return (
                    <li
                      key={v.value}
                      className="relative flex h-6 items-center justify-between gap-2 overflow-hidden rounded-sm px-2 text-meta"
                      aria-label={`${tag.key} ${v.value}: ${pct}`}
                    >
                      <span
                        aria-hidden
                        className="absolute inset-y-0 start-0 bg-brand-subtle"
                        style={{ width: `${share}%` }}
                      />
                      <span className="relative min-w-0 truncate" title={v.value}>
                        {v.value}
                      </span>
                      <span className="relative shrink-0 text-muted-foreground tabular-nums">
                        {pct} · {formatNumber(v.count)}
                      </span>
                    </li>
                  );
                })}
              </ul>
            </section>
          ))}
        </div>
      )}
    </AsideSection>
  );
}

function activityText(a: Activity, names: Map<string, string>, meId: string): string {
  const d = a.data ?? {};
  const s = (k: string) => (d[k] == null ? "" : String(d[k]));
  switch (a.kind) {
    case "comment":
      return s("text");
    case "status":
      return t("issues.act_status", { to: s("to") || s("status") });
    case "assign":
      return d.to || d.assignee
        ? t("issues.act_assign", {
            who: assigneeLabel(s("to") || s("assignee"), meId, names) ?? "",
          })
        : t("issues.act_unassign");
    case "priority":
      return t("issues.act_priority", { to: s("to") || s("priority_override") || "auto" });
    case "regression":
      return t("issues.act_regression", { release: s("release") || "—" });
    case "merge":
      return t("issues.act_merge");
    case "link":
      return t("issues.act_link", { url: s("url") });
    default:
      return `${a.kind}: ${JSON.stringify(d)}`;
  }
}

function ActivityLog({
  writable,
  names,
  meId,
  org,
}: {
  writable: boolean;
  names: Map<string, string>;
  meId: string;
  org: MeOrg;
}) {
  const api = useApi();
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const input = { env_id: env.id, id: params.issueId, limit: 100 };
  const q = useInfiniteQuery({
    queryKey: ["issues.activities", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ activities: Activity[]; next: string | null }>(
        "issues.activities",
        { ...input, after: pageParam },
        { signal },
      ),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
  });
  const [text, setText] = useState("");
  const comment = useOpMutation<unknown>("issues.comment", {
    onSuccess: () => setText(""),
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (text.trim()) comment.mutate({ env_id: env.id, id: params.issueId, text: text.trim() });
  }
  const rows = q.data?.pages.flatMap((p) => p.activities) ?? [];
  const who = (a: Activity) =>
    a.actor_kind === "member" && a.actor_id
      ? (assigneeLabel(a.actor_id, meId, names) ?? a.actor_id)
      : a.actor_kind;
  return (
    <div className="flex max-w-2xl flex-col gap-6">
      {writable && (
        <form className="flex flex-col gap-2" onSubmit={submit}>
          <Field>
            <FieldLabel>{t("issues.comment")}</FieldLabel>
            <Textarea
              rows={3}
              maxLength={10_000}
              value={text}
              onChange={(e) => setText(e.target.value)}
            />
          </Field>
          <div>
            <Button type="submit" size="sm" loading={comment.isPending} disabled={!text.trim()}>
              {t("issues.comment_post")}
            </Button>
          </div>
        </form>
      )}
      {q.isPending ? (
        <ListSkeleton rows={4} />
      ) : q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : rows.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("issues.no_activity")}</p>
      ) : (
        <ol className="flex flex-col" aria-label={t("issues.activity")}>
          {rows.map((a) => (
            <li
              key={a.id}
              className="relative flex gap-3 pb-5 before:absolute before:start-[7px] before:top-5 before:bottom-0 before:w-px before:bg-border last:before:hidden"
            >
              <span className="mt-0.5 flex size-4 shrink-0 items-center justify-center rounded-full border bg-card">
                {a.kind === "comment" ? (
                  <MessageSquare aria-hidden className="size-2.5 text-muted-foreground" />
                ) : (
                  <span aria-hidden className="size-1.5 rounded-full bg-gray-600" />
                )}
              </span>
              <div className="flex min-w-0 flex-col gap-1">
                <span className="flex items-center gap-1.5 text-meta text-muted-foreground">
                  {a.actor_kind === "member" && a.actor_id && (
                    <MemberAvatar org={org} id={a.actor_id} />
                  )}
                  <span className="font-medium text-foreground">{who(a)}</span> ·{" "}
                  <time dateTime={a.inserted_at} title={formatDateTime(a.inserted_at)}>
                    {formatDateTime(a.inserted_at)}
                  </time>
                </span>
                {a.kind === "comment" ? (
                  <p className="whitespace-pre-wrap break-words rounded-xl border bg-card px-3 py-2 text-body">
                    {activityText(a, names, meId)}
                  </p>
                ) : (
                  <span className="text-body">{activityText(a, names, meId)}</span>
                )}
              </div>
            </li>
          ))}
        </ol>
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
    </div>
  );
}

const PROVIDERS = ["github", "linear", "jira", "other"] as const;

function Links({ i, writable }: { i: IssueDetail; writable: boolean }) {
  const { env } = Route.useRouteContext();
  const [url, setUrl] = useState("");
  const [provider, setProvider] = useState<string>("github");
  const link = useOpMutation<unknown>("issues.link", {
    onSuccess: () => setUrl(""),
    onError: (e) => toast.error(e),
  });
  function submit(e: FormEvent) {
    e.preventDefault();
    if (/^https?:\/\//i.test(url.trim()))
      link.mutate({ env_id: env.id, id: i.id, url: url.trim(), provider });
  }
  return (
    <AsideSection title={t("issues.links")}>
      {i.links.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("issues.no_links")}</p>
      ) : (
        <ul className="flex flex-col gap-1">
          {i.links.map((l) => (
            <li key={l.url} className="flex min-w-0 items-center gap-2 text-body">
              <ExternalLink aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
              <a
                href={l.url}
                target="_blank"
                rel="noopener noreferrer"
                className="min-w-0 truncate underline-offset-2 hover:underline"
                title={l.url}
              >
                {l.title || l.url}
              </a>
              {l.provider && (
                <span className="shrink-0 text-meta text-muted-foreground">{l.provider}</span>
              )}
              {writable && (
                <Button
                  size="icon-xs"
                  variant="ghost"
                  className="ms-auto"
                  aria-label={t("issues.link_remove", { url: l.url })}
                  onClick={() =>
                    link.mutate({ env_id: env.id, id: i.id, url: l.url, remove: true })
                  }
                >
                  <Trash2 aria-hidden />
                </Button>
              )}
            </li>
          ))}
        </ul>
      )}
      {writable && (
        <form className="flex flex-col gap-2" onSubmit={submit}>
          <Input
            aria-label={t("issues.link_url")}
            type="url"
            size="sm"
            required
            maxLength={2000}
            placeholder="https://github.com/acme/app/issues/1"
            value={url}
            onChange={(e) => setUrl(e.target.value)}
          />
          <div className="flex gap-2">
            <Choice
              className="flex-1"
              label={t("issues.link_provider")}
              value={provider}
              options={PROVIDERS.map((p) => ({ value: p, label: p }))}
              onChange={setProvider}
            />
            <Button type="submit" size="sm" variant="outline" loading={link.isPending}>
              <Link2 aria-hidden />
              {t("issues.link_add")}
            </Button>
          </div>
        </form>
      )}
    </AsideSection>
  );
}

function AlertRules() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const readable = can(project, "alerts:read");
  const q = useOpQuery<{ rules: AlertRule[] }>(
    "crash_alert_rules.list",
    { env_id: env.id, limit: 50 },
    { enabled: readable },
  );
  if (!readable) return null;
  const rules = (q.data?.rules ?? []).filter((r) => r.enabled);
  return (
    <AsideSection
      title={t("issues.alert_rules")}
      actions={
        <Button
          variant="ghost"
          size="xs"
          render={
            <Link
              to="/$org/$project/$env/settings/crash-alerts"
              params={{ org: params.org, project: params.project, env: params.env }}
            />
          }
        >
          {t("issues.manage_alerts")}
        </Button>
      }
    >
      {q.isPending ? (
        <ListSkeleton rows={2} />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : rules.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("issues.no_alert_rules")}</p>
      ) : (
        <ul className="flex flex-col gap-1.5 text-body">
          {rules.map((r) => (
            <li key={r.id} className="flex min-w-0 items-center gap-2">
              <BellRing aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
              <span className="min-w-0 truncate">{r.name}</span>
              <span className="ms-auto shrink-0 text-meta text-muted-foreground">
                {r.actions
                  .map((a) => t(`alerts.action_${String(a.type)}` as MessageKey))
                  .join(", ")}
              </span>
            </li>
          ))}
        </ul>
      )}
    </AsideSection>
  );
}
