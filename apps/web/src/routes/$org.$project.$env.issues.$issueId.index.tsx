// One crash issue (08 §2.5 `/issues/$issueId`, 06 §2.7): `issues.get` (state, priority, counts, hourly chart), the
// latest event through <OccurrenceView> (symbolicated stack, breadcrumbs, before the crash, flags at crash time,
// tags, attachments), its events (`crashes.list` issue_id), the tag distribution (`issues.tags`), activity and
// comments (`issues.activities`, `issues.comment`), state actions (`issues.update`), assignee, priority override,
// tracker links (`issues.link`) and the environment's alert rules (`crash_alert_rules.list`).
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { ArrowLeft, BellRing, ExternalLink, Link2, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AssigneePicker, assigneeLabel, useMemberNames } from "@/components/crashes/assignee";
import {
  IssueBadges,
  type IssueChanges,
  StatusActions,
  stateNote,
} from "@/components/crashes/issue-parts";
import { OccurrenceView } from "@/components/crashes/occurrence-view";
import { Choice } from "@/components/data/parts";
import { TimeChart } from "@/components/data/time-chart";
import { MemberAvatar } from "@/components/member-avatar";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Progress } from "@/components/ui/progress";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ApiError, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  type Activity,
  type AlertRule,
  type CrashPage,
  type IssueDetail,
  type IssueStats,
  levelVariant,
  type OccurrenceDetail,
  type TagDistribution,
  title,
} from "@/lib/crashes";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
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
  const back = (
    <Button
      variant="ghost"
      size="sm"
      render={
        <Link
          to="/$org/$project/$env/issues"
          params={{ org: params.org, project: params.project, env: params.env }}
        />
      }
    >
      <ArrowLeft aria-hidden />
      {t("issues.back")}
    </Button>
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <div className="flex flex-col gap-2 p-6">
        <div>{back}</div>
        <QueryError
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </div>
    );
  const i = q.data;
  const note = stateNote(i);
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>{back}</div>
      <header className="flex flex-wrap items-start justify-between gap-4">
        <div className="flex min-w-0 flex-col gap-2">
          <p className="font-mono text-muted-foreground text-sm">{i.short_id}</p>
          <h1 className="break-words text-title">{i.title}</h1>
          {i.culprit && (
            <p className="break-all font-mono text-muted-foreground text-sm">{i.culprit}</p>
          )}
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant={levelVariant(i.level)}>{i.level}</Badge>
            <IssueBadges issue={i} />
            {i.platform && <Badge variant="outline">{i.platform}</Badge>}
            {note && <span className="text-muted-foreground text-sm">{note}</span>}
          </div>
          {i.merged_into_id && (
            <p className="text-sm">
              {t("issues.merged_into")}{" "}
              <Link
                to="/$org/$project/$env/issues/$issueId"
                params={{ ...params, issueId: i.merged_into_id }}
                className="font-mono underline-offset-2 hover:underline"
              >
                {i.merged_into_id}
              </Link>
            </p>
          )}
        </div>
        {writable && (
          <div className="flex flex-wrap items-center gap-2">
            <StatusActions status={i.status} onChange={change} pending={update.isPending} />
          </div>
        )}
      </header>
      <Stats i={i} />
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-[minmax(0,1fr)_20rem]">
        <Tabs defaultValue="latest" className="min-w-0">
          <TabsList className="max-w-full overflow-x-auto">
            <TabsTab value="latest">{t("issues.latest")}</TabsTab>
            <TabsTab value="events">{t("issues.events")}</TabsTab>
            <TabsTab value="tags">{t("crashes.tags")}</TabsTab>
            <TabsTab value="activity">{t("issues.activity")}</TabsTab>
          </TabsList>
          <TabsPanel value="latest" className="pt-4">
            {i.stats?.latest_id ? (
              <Latest id={i.stats.latest_id} />
            ) : (
              <p className="text-muted-foreground text-sm">{t("issues.no_latest")}</p>
            )}
          </TabsPanel>
          <TabsPanel value="events" className="pt-4">
            <Events />
          </TabsPanel>
          <TabsPanel value="tags" className="pt-4">
            <Tags />
          </TabsPanel>
          <TabsPanel value="activity" className="pt-4">
            <ActivityLog writable={writable} names={names} meId={me.member.id} org={org} />
          </TabsPanel>
        </Tabs>
        <aside className="flex flex-col gap-4" aria-label={t("issues.details")}>
          <Card>
            <CardHeader>
              <CardTitle>
                <h2>{t("issues.assignee")}</h2>
              </CardTitle>
              <CardDescription>
                {assigneeLabel(i.assignee_id, me.member.id, names) ?? t("issues.unassigned")}
              </CardDescription>
            </CardHeader>
            {writable && (
              <CardPanel>
                <AssigneePicker
                  org={org}
                  meId={me.member.id}
                  current={i.assignee_id}
                  pending={update.isPending}
                  onAssign={(assignee) => change({ assignee })}
                />
              </CardPanel>
            )}
          </Card>
          <Card>
            <CardHeader>
              <CardTitle>
                <h2>{t("issues.priority")}</h2>
              </CardTitle>
              <CardDescription>
                {t("issues.priority_explain", { auto: i.priority_auto })}
              </CardDescription>
            </CardHeader>
            {writable && (
              <CardPanel>
                <Choice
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
              </CardPanel>
            )}
          </Card>
          <Links i={i} writable={writable} />
          <AlertRules />
          {i.merged_ids.length > 0 && (
            <Card>
              <CardHeader>
                <CardTitle>
                  <h2>{t("issues.merged_ids")}</h2>
                </CardTitle>
              </CardHeader>
              <CardPanel>
                <ul className="flex flex-col gap-1 font-mono text-xs">
                  {i.merged_ids.map((m) => (
                    <li key={m}>{m}</li>
                  ))}
                </ul>
              </CardPanel>
            </Card>
          )}
        </aside>
      </div>
    </div>
  );
}

function Stats({ i }: { i: IssueDetail }) {
  const s = i.stats;
  const tile = (label: string, value: string, sub?: string | null) => (
    <div className="flex min-w-0 flex-col gap-0.5 rounded-lg border p-3">
      <span className="text-muted-foreground text-xs">{label}</span>
      <span className="font-semibold text-xl tabular-nums">{value}</span>
      {sub && <span className="truncate font-mono text-muted-foreground text-xs">{sub}</span>}
    </div>
  );
  return (
    <section className="flex flex-col gap-3" aria-label={t("issues.stats")}>
      <div className="grid grid-cols-2 gap-3 md:grid-cols-3 xl:grid-cols-6">
        {tile(
          t("issues.events"),
          s ? formatNumber(s.occurrences) : `≈ ${formatNumber(i.times_seen)}`,
        )}
        {tile(t("issues.users"), s ? formatNumber(s.users) : "—")}
        {tile(t("issues.events_24h"), s ? formatNumber(s.occurrences_24h) : "—")}
        {tile(t("issues.users_24h"), s ? formatNumber(s.users_24h) : "—")}
        {tile(t("issues.first_seen"), formatAgo(i.first_seen_at), i.first_release)}
        {tile(t("issues.last_seen"), formatAgo(i.last_seen_at), i.last_release)}
      </div>
      {s ? (
        <TimeChart
          points={denseHourly(s.hourly)}
          label={t("issues.hourly")}
          xLabel={t("crashes.time")}
          yLabel={t("issues.events")}
          format={(ms) =>
            new Date(ms).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })
          }
          height={120}
        />
      ) : (
        <p className="text-muted-foreground text-sm">{t("issues.stats_unavailable")}</p>
      )}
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
    return <p className="text-muted-foreground text-sm">{t("issues.no_crash_read")}</p>;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return (
    <OccurrenceView
      c={q.data}
      envId={env.id}
      projectId={project.id}
      heading="h2"
      actions={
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
      }
    />
  );
}

function Events() {
  const api = useApi();
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const input = { env_id: env.id, issue_id: params.issueId, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["crashes.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<CrashPage>("crashes.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    enabled: can(project, "crashes:read"),
    refetchOnWindowFocus: false,
  });
  if (!can(project, "crashes:read"))
    return <p className="text-muted-foreground text-sm">{t("issues.no_crash_read")}</p>;
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-40 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.occurrences);
  if (rows.length === 0)
    return <p className="text-muted-foreground text-sm">{t("issues.no_events")}</p>;
  return (
    <div className="flex flex-col gap-3">
      <Table aria-label={t("issues.events")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("crashes.time")}</TableHead>
            <TableHead>{t("crashes.exception")}</TableHead>
            <TableHead>{t("crashes.release")}</TableHead>
            <TableHead>{t("crashes.os")}</TableHead>
            <TableHead>{t("crashes.user")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r) => (
            <TableRow key={r.id}>
              <TableCell className="whitespace-nowrap tabular-nums">
                <Link
                  to="/$org/$project/$env/issues/$issueId/occurrences/$crashId"
                  params={{ ...params, crashId: r.id }}
                  className="underline-offset-2 hover:underline"
                >
                  <time dateTime={r.ts}>{formatDateTime(r.ts)}</time>
                </Link>
              </TableCell>
              <TableCell className="max-w-md truncate">{title(r)}</TableCell>
              <TableCell className="font-mono text-xs">{r.release}</TableCell>
              <TableCell>{[r.os, r.os_version].filter(Boolean).join(" ")}</TableCell>
              <TableCell className="font-mono text-xs">
                {r.distinct_id ?? (
                  <span className="text-muted-foreground">{t("crashes.hidden")}</span>
                )}
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.isError && <QueryError error={q.error} retry={() => void q.fetchNextPage()} />}
      {q.hasNextPage && (
        <div>
          <Button
            variant="outline"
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
    <div className="flex flex-col gap-3">
      <div className="flex items-center gap-2">
        <Choice
          label={t("issues.window")}
          value={days}
          options={["7", "30", "90"].map((d) => ({
            value: d,
            label: t("issues.last_days", { n: d }),
          }))}
          onChange={setDays}
        />
      </div>
      {q.isPending ? (
        <Skeleton className="h-40 w-full" />
      ) : q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.data.tags.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("issues.no_tags")}</p>
      ) : (
        <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
          {q.data.tags.map((tag) => (
            <section
              key={tag.key}
              aria-label={tag.key}
              className="flex min-w-0 flex-col gap-2 rounded-lg border p-3"
            >
              <h3 className="font-medium font-mono text-sm">{tag.key}</h3>
              <ul className="flex flex-col gap-1.5">
                {tag.values.map((v) => {
                  const share = q.data.total ? (v.count / q.data.total) * 100 : 0;
                  const pct = `${Number(share.toFixed(share < 10 ? 1 : 0))} %`;
                  return (
                    <li key={v.value} className="flex flex-col gap-0.5">
                      <span className="flex items-baseline justify-between gap-2 text-xs">
                        <span className="min-w-0 truncate font-mono" title={v.value}>
                          {v.value}
                        </span>
                        <span className="shrink-0 tabular-nums text-muted-foreground">
                          {pct} · {formatNumber(v.count)}
                        </span>
                      </span>
                      <Progress value={share} aria-label={`${tag.key} ${v.value}: ${pct}`} />
                    </li>
                  );
                })}
              </ul>
            </section>
          ))}
        </div>
      )}
    </div>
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
  return (
    <div className="flex flex-col gap-4">
      {q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("issues.no_activity")}</p>
      ) : (
        <ol className="flex flex-col gap-3" aria-label={t("issues.activity")}>
          {rows.map((a) => (
            <li key={a.id} className="flex flex-col gap-0.5 border-s-2 ps-3">
              <span className="flex items-center gap-1.5 text-muted-foreground text-xs">
                {a.actor_kind === "member" && a.actor_id && (
                  <MemberAvatar org={org} id={a.actor_id} />
                )}
                {a.actor_kind === "member" && a.actor_id
                  ? assigneeLabel(a.actor_id, meId, names)
                  : a.actor_kind}{" "}
                · <time dateTime={a.inserted_at}>{formatDateTime(a.inserted_at)}</time>
              </span>
              <span
                className={
                  a.kind === "comment" ? "whitespace-pre-wrap break-words text-sm" : "text-sm"
                }
              >
                {activityText(a, names, meId)}
              </span>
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
            <Button type="submit" loading={comment.isPending} disabled={!text.trim()}>
              {t("issues.comment_post")}
            </Button>
          </div>
        </form>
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
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("issues.links")}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {i.links.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("issues.no_links")}</p>
        ) : (
          <ul className="flex flex-col gap-1.5">
            {i.links.map((l) => (
              <li key={l.url} className="flex items-center gap-2 text-sm">
                <ExternalLink aria-hidden className="size-4 shrink-0" />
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
                  <Badge variant="outline" size="sm">
                    {l.provider}
                  </Badge>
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
              required
              maxLength={2000}
              placeholder="https://github.com/acme/app/issues/1"
              value={url}
              onChange={(e) => setUrl(e.target.value)}
            />
            <div className="flex gap-2">
              <Choice
                label={t("issues.link_provider")}
                value={provider}
                options={PROVIDERS.map((p) => ({ value: p, label: p }))}
                onChange={setProvider}
              />
              <Button type="submit" variant="outline" loading={link.isPending}>
                <Link2 aria-hidden />
                {t("issues.link_add")}
              </Button>
            </div>
          </form>
        )}
      </CardPanel>
    </Card>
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
    <Card>
      <CardHeader>
        <CardTitle>
          <h2>{t("issues.alert_rules")}</h2>
        </CardTitle>
        <CardDescription>{t("issues.alert_rules_body")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-2">
        {q.isPending ? (
          <Skeleton className="h-10 w-full" />
        ) : q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : rules.length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("issues.no_alert_rules")}</p>
        ) : (
          <ul className="flex flex-col gap-1 text-sm">
            {rules.map((r) => (
              <li key={r.id} className="flex items-center gap-2">
                <BellRing aria-hidden className="size-4 shrink-0" />
                <span className="min-w-0 truncate">{r.name}</span>
                <span className="ms-auto text-muted-foreground text-xs">
                  {r.actions.map((a) => String(a.type)).join(", ")}
                </span>
              </li>
            ))}
          </ul>
        )}
        <div>
          <Button
            variant="ghost"
            size="sm"
            render={
              <Link
                to="/$org/$project/$env/settings/crash-alerts"
                params={{ org: params.org, project: params.project, env: params.env }}
              />
            }
          >
            {t("issues.manage_alerts")}
          </Button>
        </div>
      </CardPanel>
    </Card>
  );
}
