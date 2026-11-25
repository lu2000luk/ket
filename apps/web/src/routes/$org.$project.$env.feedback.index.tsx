// Feedback inbox (08 §2.5 Feedback, 06 §3.3): `feedback.list` newest first, keyset pages, status tabs and filters
// in the URL, bulk triage through `feedback.bulk_update`, and "run triage now" (`feedback.triage`, 06 §3.4).

import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ClipboardList, Inbox, Layers, Settings2, Sparkles, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import {
  ScreenshotMark,
  SentimentBadge,
  StatusBadge,
  useFeedbackSettings,
  useMembers,
} from "@/components/feedback/parts";
import { Page, PageHeader } from "@/components/page";
import { NoAccess, QueryError } from "@/components/states";
import { PersonAvatar } from "@/components/ui/avatar";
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
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpMutation } from "@/lib/api";
import {
  BUILTIN_KINDS,
  type FeedbackPage,
  memberName,
  rowLabel,
  SOURCES,
  STATUSES,
  type Status,
} from "@/lib/feedback";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export interface FeedbackSearch {
  status?: Status;
  kind?: string;
  source?: string;
  sentiment_value?: string;
  q?: string;
  triaged?: "yes" | "no";
  assignee_member_id?: string;
  cluster_id?: string;
  survey_id?: string;
  tag?: string;
}

/** History state the inbox leaves on links to one row, read back by the detail's "Inbox" link. */
export interface InboxState {
  feedbackList?: FeedbackSearch;
}

const str = (v: unknown, max: number) =>
  typeof v === "string" && v.trim() !== "" && v.length <= max ? v.trim() : undefined;

export function parseFeedbackSearch(s: Record<string, unknown>): FeedbackSearch {
  const out: FeedbackSearch = {
    status: STATUSES.find((x) => x === s.status),
    kind: str(s.kind, 32),
    source: str(s.source, 32),
    sentiment_value: str(s.sentiment_value, 32),
    q: str(s.q, 200),
    triaged: s.triaged === "yes" || s.triaged === "no" ? s.triaged : undefined,
    assignee_member_id: str(s.assignee_member_id, 64),
    cluster_id: str(s.cluster_id, 64),
    survey_id: str(s.survey_id, 64),
    tag: str(s.tag, 64),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

/** The Op input of a search: `triaged` is a boolean there. */
export function listInput(envId: string, s: FeedbackSearch) {
  const { triaged, ...rest } = s;
  return {
    env_id: envId,
    ...rest,
    ...(triaged ? { triaged: triaged === "yes" } : {}),
    limit: PAGE,
  };
}

export const Route = createFileRoute("/$org/$project/$env/feedback/")({
  validateSearch: parseFeedbackSearch,
  head: () => ({ meta: [{ title: `${t("fb.title")} · Ket` }] }),
  component: FeedbackInbox,
});

const PAGE = 50;
const ALL = "all";

function FeedbackInbox() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  if (!can(project, "feedback:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("fb.title")}
        description={t("fb.subtitle")}
        actions={
          <div className="flex flex-wrap gap-2">
            {can(project, "feedback:write") && <TriageNow />}
            <Button
              variant="outline"
              render={<Link to="/$org/$project/$env/feedback/clusters" params={params} />}
            >
              <Layers aria-hidden />
              {t("fb.clusters")}
            </Button>
            {can(project, "surveys:read") && (
              <Button
                variant="outline"
                render={<Link to="/$org/$project/$env/surveys" params={params} />}
              >
                <ClipboardList aria-hidden />
                {t("fb.surveys")}
              </Button>
            )}
            <Button
              variant="outline"
              render={<Link to="/$org/$project/$env/settings/feedback" params={params} />}
            >
              <Settings2 aria-hidden />
              {t("fb.settings")}
            </Button>
          </div>
        }
      />
      <StatusTabs search={search} />
      {/* remount on URL change so the form shows what is applied */}
      <Filters key={JSON.stringify(search)} search={search} />
      <Scoped search={search} />
      {/* keyed: a new search starts with no selection, so bulk actions never hit rows no longer listed */}
      <FeedbackTable key={JSON.stringify(search)} search={search} />
    </Page>
  );
}

function TriageNow() {
  const { env } = Route.useRouteContext();
  const run = useOpMutation<{ queued: boolean; ai_triage: boolean }>("feedback.triage", {
    onSuccess: (r) =>
      r.queued ? toast.success(t("fb.triage_queued")) : toast.error(t("fb.triage_off")),
    onError: (e) => toast.error(e),
  });
  return (
    <Button
      variant="outline"
      loading={run.isPending}
      onClick={() => run.mutate({ env_id: env.id })}
    >
      <Sparkles aria-hidden />
      {t("fb.triage_now")}
    </Button>
  );
}

function StatusTabs({ search }: { search: FeedbackSearch }) {
  const params = Route.useParams();
  const tabs: (Status | undefined)[] = [undefined, ...STATUSES];
  return (
    <nav aria-label={t("fb.status")}>
      <SegmentedControl className="max-w-full overflow-x-auto">
        {tabs.map((s) => (
          <SegmentedControlItem
            key={s ?? ALL}
            aria-current={search.status === s ? "page" : undefined}
            render={
              <Link
                to="/$org/$project/$env/feedback"
                params={params}
                search={{ ...search, status: s }}
              />
            }
          >
            {s ? t(`fb.status_${s}` as MessageKey) : t("fb.all")}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
    </nav>
  );
}

function Filters({ search }: { search: FeedbackSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const { project, env, me } = Route.useRouteContext();
  const settings = useFeedbackSettings(project.id, env.id);
  const [kind, setKind] = useState(search.kind ?? ALL);
  const [source, setSource] = useState(search.source ?? ALL);
  const [sentiment, setSentiment] = useState(search.sentiment_value ?? ALL);
  const [triaged, setTriaged] = useState<string>(search.triaged ?? ALL);
  const [assignee, setAssignee] = useState(search.assignee_member_id ?? ALL);

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const pick = (v: string) => (v === ALL ? undefined : v);
    void navigate({
      search: parseFeedbackSearch({
        ...search,
        q: String(f.get("q") ?? ""),
        kind: pick(kind),
        source: pick(source),
        sentiment_value: pick(sentiment),
        triaged: pick(triaged),
        assignee_member_id: pick(assignee),
      }),
    });
  }

  const eff = settings.data?.effective;
  const withCurrent = (opts: { value: string; label: string }[], cur?: string) =>
    cur && !opts.some((o) => o.value === cur) ? [...opts, { value: cur, label: cur }] : opts;
  const kinds = withCurrent(
    [
      { value: ALL, label: t("fb.all_kinds") },
      ...(eff?.kinds ?? BUILTIN_KINDS).map((k) => ({ value: k, label: k })),
    ],
    search.kind,
  );
  const sources = withCurrent(
    [
      { value: ALL, label: t("fb.all_sources") },
      ...SOURCES.map((s) => ({ value: s, label: t(`fb.source_${s}` as MessageKey) })),
    ],
    search.source,
  );
  const sentiments = withCurrent(
    [
      { value: ALL, label: t("fb.all_sentiments") },
      ...(eff?.sentiment_options ?? []).map((o) => ({ value: o.value, label: o.label })),
    ],
    search.sentiment_value,
  );
  const triage = [
    { value: ALL, label: t("fb.triage_any") },
    { value: "yes", label: t("fb.triage_done") },
    { value: "no", label: t("fb.triage_pending") },
  ];
  const assignees = withCurrent(
    [
      { value: ALL, label: t("fb.anyone") },
      { value: me.member.id, label: t("fb.assigned_to_me") },
    ],
    search.assignee_member_id,
  );

  return (
    <form aria-label={t("fb.filters")} className="flex flex-wrap items-end gap-3" onSubmit={submit}>
      <Field className="w-64">
        <FieldLabel>{t("fb.search")}</FieldLabel>
        <Input
          name="q"
          type="search"
          defaultValue={search.q ?? ""}
          maxLength={200}
          placeholder={t("fb.search_placeholder")}
        />
      </Field>
      <Field>
        <FieldLabel>{t("fb.kind")}</FieldLabel>
        <Choice label={t("fb.kind")} value={kind} options={kinds} onChange={setKind} />
      </Field>
      <Field>
        <FieldLabel>{t("fb.source")}</FieldLabel>
        <Choice label={t("fb.source")} value={source} options={sources} onChange={setSource} />
      </Field>
      <Field>
        <FieldLabel>{t("fb.sentiment")}</FieldLabel>
        <Choice
          label={t("fb.sentiment")}
          value={sentiment}
          options={sentiments}
          onChange={setSentiment}
        />
      </Field>
      <Field>
        <FieldLabel>{t("fb.ai_triage")}</FieldLabel>
        <Choice label={t("fb.ai_triage")} value={triaged} options={triage} onChange={setTriaged} />
      </Field>
      <Field>
        <FieldLabel>{t("fb.assignee")}</FieldLabel>
        <Choice
          label={t("fb.assignee")}
          value={assignee}
          options={assignees}
          onChange={setAssignee}
        />
      </Field>
      <div className="flex gap-2">
        <Button type="submit">{t("fb.apply")}</Button>
        <Button
          type="button"
          variant="ghost"
          onClick={() => void navigate({ search: search.status ? { status: search.status } : {} })}
        >
          {t("fb.reset")}
        </Button>
      </div>
    </form>
  );
}

/** Filters set by links from other pages (a cluster, a survey, a tag), each removable. */
function Scoped({ search }: { search: FeedbackSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const chips = (
    [
      ["cluster_id", "fb.scope_cluster"],
      ["survey_id", "fb.scope_survey"],
      ["tag", "fb.scope_tag"],
    ] as const
  ).filter(([k]) => search[k]);
  if (chips.length === 0) return null;
  return (
    <div className="flex flex-wrap gap-2">
      {chips.map(([k, label]) => (
        <Badge key={k} variant="outline" size="lg" className="gap-1.5 ps-2">
          {t(label, { id: search[k] ?? "" })}
          <button
            type="button"
            className="rounded-sm p-0.5 hover:bg-accent"
            aria-label={t("fb.scope_clear", { name: t(label, { id: search[k] ?? "" }) })}
            onClick={() => void navigate({ search: { ...search, [k]: undefined } })}
          >
            <X className="size-3" aria-hidden />
          </button>
        </Badge>
      ))}
    </div>
  );
}

/** `feedback.bulk_update` takes at most 100 ids. */
const BULK_MAX = 100;

function FeedbackTable({ search }: { search: FeedbackSearch }) {
  const api = useApi();
  const { org, project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const members = useMembers(org.id);
  const input = listInput(env.id, search);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const q = useInfiniteQuery({
    queryKey: ["feedback.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<FeedbackPage>("feedback.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    staleTime: 0,
    refetchOnWindowFocus: false,
  });

  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.feedback);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Inbox aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("fb.empty")}</EmptyTitle>
          <EmptyDescription>{t("fb.empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );

  const writable = can(project, "feedback:write");
  const allOn = rows.length > 0 && selected.size >= Math.min(rows.length, BULK_MAX);
  const toggle = (id: string, on: boolean) =>
    setSelected((s) => {
      const n = new Set(s);
      if (on) n.add(id);
      else n.delete(id);
      return n;
    });

  return (
    <>
      {writable && selected.size > 0 && (
        <BulkBar ids={[...selected]} onDone={() => setSelected(new Set())} />
      )}
      <Table aria-label={t("fb.inbox")}>
        <TableHeader>
          <TableRow>
            {writable && (
              <TableHead className="w-8">
                <Checkbox
                  aria-label={t("fb.select_all")}
                  checked={allOn}
                  indeterminate={!allOn && selected.size > 0}
                  onCheckedChange={(on) =>
                    setSelected(on ? new Set(rows.slice(0, BULK_MAX).map((r) => r.id)) : new Set())
                  }
                />
              </TableHead>
            )}
            <TableHead>{t("fb.time")}</TableHead>
            <TableHead>{t("fb.status")}</TableHead>
            <TableHead>{t("fb.kind")}</TableHead>
            <TableHead>{t("fb.sentiment")}</TableHead>
            <TableHead>{t("fb.message")}</TableHead>
            <TableHead>{t("fb.assignee")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r) => (
            <TableRow key={r.id} data-state={selected.has(r.id) ? "selected" : undefined}>
              {writable && (
                <TableCell>
                  <Checkbox
                    aria-label={t("fb.select_row", { message: rowLabel(r.message ?? r.id) })}
                    checked={selected.has(r.id)}
                    disabled={!selected.has(r.id) && selected.size >= BULK_MAX}
                    onCheckedChange={(on) => toggle(r.id, on)}
                  />
                </TableCell>
              )}
              <TableCell className="whitespace-nowrap tabular-nums">
                <time dateTime={r.inserted_at}>{formatDateTime(r.inserted_at)}</time>
              </TableCell>
              <TableCell>
                <StatusBadge status={r.status} />
              </TableCell>
              <TableCell>
                <span className="flex items-center gap-1.5">
                  {r.kind}
                  {r.priority != null && (
                    <Badge variant={r.priority <= 2 ? "warning" : "outline"} size="sm">
                      P{r.priority}
                    </Badge>
                  )}
                </span>
              </TableCell>
              <TableCell>
                <SentimentBadge f={r} />
              </TableCell>
              <TableCell className="max-w-xl">
                <span className="flex items-center gap-2">
                  <Link
                    to="/$org/$project/$env/feedback/$feedbackId"
                    params={{ ...params, feedbackId: r.id }}
                    state={(prev) => ({ ...prev, feedbackList: search }) as typeof prev}
                    className="min-w-0 truncate font-medium underline-offset-2 hover:underline focus-visible:underline"
                  >
                    {r.message || t("fb.no_message")}
                  </Link>
                  <ScreenshotMark f={r} />
                </span>
                {(r.ai?.summary || r.tags.length > 0) && (
                  <span className="flex min-w-0 items-center gap-1.5 text-muted-foreground text-xs">
                    {r.tags.map((tag) => (
                      <Badge key={tag} variant="secondary" size="sm">
                        {tag}
                      </Badge>
                    ))}
                    {r.ai?.summary && <span className="truncate">{r.ai.summary}</span>}
                  </span>
                )}
              </TableCell>
              <TableCell className="whitespace-nowrap text-sm">
                {r.assignee_member_id ? (
                  <span className="flex items-center gap-1.5">
                    <PersonAvatar
                      name={memberName(members.get(r.assignee_member_id), r.assignee_member_id)}
                      id={r.assignee_member_id}
                      size={16}
                    />
                    {memberName(members.get(r.assignee_member_id), r.assignee_member_id)}
                  </span>
                ) : (
                  <span className="text-muted-foreground">—</span>
                )}
              </TableCell>
            </TableRow>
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
          {t("fb.loaded", { n: formatNumber(rows.length) })}
        </span>
        {q.hasNextPage && (
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("fb.load_more")}
          </Button>
        )}
      </div>
    </>
  );
}

function BulkBar({ ids, onDone }: { ids: string[]; onDone: () => void }) {
  const { env, me } = Route.useRouteContext();
  const [status, setStatus] = useState<string>("triaged");
  const bulk = useOpMutation<{ updated: number }>("feedback.bulk_update", {
    onSuccess: (r) => {
      toast.success(t("fb.bulk_done", { n: formatNumber(r.updated) }));
      onDone();
    },
    onError: (e) => toast.error(e),
  });
  const send = (patch: Record<string, unknown>) => bulk.mutate({ env_id: env.id, ids, ...patch });
  return (
    <section
      aria-label={t("fb.bulk")}
      className="flex flex-wrap items-center gap-2 rounded-lg border bg-muted/50 p-2"
    >
      <span className="px-1 font-medium text-sm" aria-live="polite">
        {t("fb.selected", { n: formatNumber(ids.length) })}
      </span>
      <Choice
        label={t("fb.bulk_status")}
        value={status}
        options={STATUSES.map((s) => ({ value: s, label: t(`fb.status_${s}` as MessageKey) }))}
        onChange={setStatus}
      />
      <Button size="sm" loading={bulk.isPending} onClick={() => send({ status })}>
        {t("fb.bulk_set_status")}
      </Button>
      <Button
        size="sm"
        variant="outline"
        onClick={() => send({ assignee_member_id: me.member.id })}
      >
        {t("fb.assign_me")}
      </Button>
      <Button size="sm" variant="outline" onClick={() => send({ assignee_member_id: null })}>
        {t("fb.unassign")}
      </Button>
      <Button size="sm" variant="ghost" onClick={onDone}>
        {t("fb.clear_selection")}
      </Button>
    </section>
  );
}
