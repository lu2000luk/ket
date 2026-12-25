// Feedback inbox (08 §2.5 Feedback, 06 §3.3): `feedback.list` newest first, keyset pages, status tabs and filter
// chips in the URL (links from clusters, surveys and tags arrive as removable chips), bulk triage through
// `feedback.bulk_update` from the selection bar, and "run triage now" (`feedback.triage`, 06 §3.4).

import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { CircleDot, Settings2, Sparkles, UserCheck } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ViewBand } from "@/components/dashboards/view-page";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, SearchTabs, SelectionBar } from "@/components/detail";
import {
  feedbackTabs,
  ScreenshotMark,
  SentimentBadge,
  StatusBadge,
  useFeedbackSettings,
  useMembers,
} from "@/components/feedback/parts";
import { FilterBar, type FilterDef } from "@/components/filter-bar";
import { MemberAvatar } from "@/components/member-avatar";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge as Badge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { useApi, useOpMutation } from "@/lib/api";
import {
  BUILTIN_KINDS,
  type FeedbackItem,
  type FeedbackPage,
  memberName,
  rowLabel,
  SOURCES,
  STATUSES,
  type Status,
} from "@/lib/feedback";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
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
  /** test survey responses (surveys.submit_test) are listed only when asked */
  include_test?: "yes";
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
    include_test: s.include_test === "yes" ? "yes" : undefined,
    tag: str(s.tag, 64),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

/** The Op input of a search: `triaged` is a boolean there. */
export function listInput(envId: string, s: FeedbackSearch) {
  const { triaged, include_test, ...rest } = s;
  return {
    env_id: envId,
    ...rest,
    ...(triaged ? { triaged: triaged === "yes" } : {}),
    ...(include_test ? { include_test: true } : {}),
    limit: PAGE,
  };
}

export const Route = createFileRoute("/$org/$project/$env/feedback/")({
  validateSearch: parseFeedbackSearch,
  head: () => ({ meta: [{ title: `${t("fb.title")} · Ket` }] }),
  component: FeedbackInbox,
});

const PAGE = 50;

function FeedbackInbox() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  if (!can(project, "feedback:read")) return <NoAccess />;
  const tabs: (Status | undefined)[] = [undefined, ...STATUSES];
  return (
    <Page>
      <PageHeader
        title={t("fb.title")}
        tabs={feedbackTabs(`/${params.org}/${params.project}/${params.env}`)}
        actions={
          <>
            <Button
              variant="ghost"
              size="icon"
              aria-label={t("fb.settings")}
              title={t("fb.settings")}
              render={<Link to="/$org/$project/$env/settings/feedback" params={params} />}
            >
              <Settings2 aria-hidden />
            </Button>
            {can(project, "feedback:write") && <TriageNow />}
          </>
        }
      />
      <ViewBand viewKey="feedback" label={t("views.band.feedback")} />
      <SearchTabs
        label={t("fb.status")}
        tabs={tabs.map((s) => ({
          label: s ? t(`fb.status_${s}` as MessageKey) : t("fb.all"),
          search: { ...search, status: s },
          active: search.status === s,
        }))}
      />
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

function SearchBox({ search }: { search: FeedbackSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [q, setQ] = useState(search.q ?? "");
  function submit(e: FormEvent) {
    e.preventDefault();
    void navigate({ search: parseFeedbackSearch({ ...search, q }) });
  }
  return (
    <form aria-label={t("fb.filters")} className="w-full max-w-xs" onSubmit={submit}>
      <Input
        type="search"
        size="sm"
        aria-label={t("fb.search")}
        value={q}
        maxLength={200}
        placeholder={t("fb.search_placeholder")}
        onChange={(e) => setQ(e.target.value)}
      />
    </form>
  );
}

function useFilters(search: FeedbackSearch): FilterDef[] {
  const { project, env, me } = Route.useRouteContext();
  const settings = useFeedbackSettings(project.id, env.id);
  const eff = settings.data?.effective;
  // a value from a link that the lists do not know stays selectable
  const withCurrent = (opts: { value: string; label: string }[], cur?: string) =>
    cur && !opts.some((o) => o.value === cur) ? [...opts, { value: cur, label: cur }] : opts;
  const free = (key: keyof FeedbackSearch, label: string) =>
    search[key]
      ? [{ key, label, options: [{ value: String(search[key]), label: String(search[key]) }] }]
      : [];
  return [
    {
      key: "kind",
      label: t("fb.kind"),
      options: withCurrent(
        (eff?.kinds ?? BUILTIN_KINDS).map((k) => ({ value: k, label: k })),
        search.kind,
      ),
    },
    {
      key: "source",
      label: t("fb.source"),
      options: withCurrent(
        SOURCES.map((s) => ({ value: s, label: t(`fb.source_${s}` as MessageKey) })),
        search.source,
      ),
    },
    {
      key: "sentiment_value",
      label: t("fb.sentiment"),
      options: withCurrent(
        (eff?.sentiment_options ?? []).map((o) => ({ value: o.value, label: o.label })),
        search.sentiment_value,
      ),
    },
    {
      key: "triaged",
      label: t("fb.ai_triage"),
      options: [
        { value: "yes", label: t("fb.triage_done") },
        { value: "no", label: t("fb.triage_pending") },
      ],
    },
    {
      key: "assignee_member_id",
      label: t("fb.assignee"),
      options: withCurrent(
        [{ value: me.member.id, label: t("fb.assigned_to_me") }],
        search.assignee_member_id,
      ),
    },
    ...free("cluster_id", t("fb.cluster")),
    ...free("survey_id", t("fb.survey")),
    ...(search.include_test
      ? [
          {
            key: "include_test",
            label: t("fb.test_responses"),
            options: [{ value: "yes", label: t("fb.test_included") }],
          },
        ]
      : []),
    ...free("tag", t("fb.tag")),
  ];
}

/** `feedback.bulk_update` takes at most 100 ids. */
const BULK_MAX = 100;

function FeedbackTable({ search }: { search: FeedbackSearch }) {
  const api = useApi();
  const { org, project, env, me } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate({ from: Route.fullPath });
  const members = useMembers(org.id);
  const filters = useFilters(search);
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

  const rows = q.data?.pages.flatMap((p) => p.feedback);
  const list = rows ?? [];
  const writable = can(project, "feedback:write");
  const bulk = useOpMutation<{ updated: number }>("feedback.bulk_update", {
    onSuccess: (r) => toast.success(t("fb.bulk_done", { n: formatNumber(r.updated) })),
    onError: (e) => toast.error(e),
  });
  const allOn = list.length > 0 && selected.size >= Math.min(list.length, BULK_MAX);
  const toggle = (id: string, on: boolean) =>
    setSelected((s) => {
      const n = new Set(s);
      if (on) n.add(id);
      else n.delete(id);
      return n;
    });
  const filtered = Object.keys(search).some((k) => k !== "status");

  const columns: Column<FeedbackItem>[] = [
    {
      id: "message",
      header: writable ? (
        <span className="flex items-center gap-3">
          <Checkbox
            aria-label={t("fb.select_all")}
            checked={allOn}
            indeterminate={!allOn && selected.size > 0}
            onCheckedChange={(on) =>
              setSelected(on ? new Set(list.slice(0, BULK_MAX).map((r) => r.id)) : new Set())
            }
          />
          {t("fb.message")}
        </span>
      ) : (
        t("fb.message")
      ),
      label: t("fb.message"),
      title: (r) => r.message ?? undefined,
      cell: (r) => (
        <span className="flex min-w-0 items-start gap-3 py-1.5">
          {writable && (
            <span className="flex pt-0.5">
              <Checkbox
                aria-label={t("fb.select_row", { message: rowLabel(r.message ?? r.id) })}
                checked={selected.has(r.id)}
                disabled={!selected.has(r.id) && selected.size >= BULK_MAX}
                onCheckedChange={(on) => toggle(r.id, on)}
              />
            </span>
          )}
          <span className="flex min-w-0 flex-col gap-0.5">
            <span className="flex min-w-0 items-center gap-2">
              <Link
                to="/$org/$project/$env/feedback/$feedbackId"
                params={{ ...params, feedbackId: r.id }}
                state={(prev) => ({ ...prev, feedbackList: search }) as typeof prev}
                className="min-w-0 truncate font-medium outline-none hover:underline focus-visible:underline"
              >
                {r.message || t("fb.no_message")}
              </Link>
              <ScreenshotMark f={r} />
            </span>
            {(r.ai?.summary || r.tags.length > 0) && (
              <span className="flex min-w-0 items-center gap-2 font-normal text-meta text-muted-foreground">
                {r.tags.map((tag) => (
                  <span
                    key={tag}
                    className="shrink-0 rounded-sm bg-muted px-1.5 text-micro leading-5"
                  >
                    {tag}
                  </span>
                ))}
                {r.ai?.summary && <span className="truncate">{r.ai.summary}</span>}
              </span>
            )}
          </span>
        </span>
      ),
    },
    { id: "status", header: t("fb.status"), cell: (r) => <StatusBadge status={r.status} /> },
    {
      id: "kind",
      header: t("fb.kind"),
      className: "max-lg:hidden",
      cell: (r) => (
        <span className="flex items-center gap-2">
          {r.kind}
          {r.priority != null && (
            <Badge tone={r.priority <= 2 ? "warning" : "neutral"} label={`P${r.priority}`} />
          )}
        </span>
      ),
    },
    { id: "sentiment", header: t("fb.sentiment"), cell: (r) => <SentimentBadge f={r} /> },
    {
      id: "assignee",
      header: t("fb.assignee"),
      className: "max-lg:hidden",
      cell: (r) =>
        r.assignee_member_id ? (
          <span className="flex min-w-0 items-center gap-2">
            <MemberAvatar org={org} id={r.assignee_member_id} />
            {memberName(members.get(r.assignee_member_id), r.assignee_member_id)}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "time",
      header: t("fb.time"),
      className: "whitespace-nowrap",
      cell: (r) => <Ago iso={r.inserted_at} />,
    },
  ];

  return (
    <div className="flex flex-col gap-3">
      {writable && selected.size > 0 && (
        <BulkBar ids={[...selected]} onDone={() => setSelected(new Set())} />
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="feedback"
          label={t("fb.inbox")}
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={q.isPending}
          onOpen={(r) =>
            void navigate({
              to: "/$org/$project/$env/feedback/$feedbackId",
              params: { ...params, feedbackId: r.id },
              state: (prev) => ({ ...prev, feedbackList: search }) as typeof prev,
            })
          }
          rowActions={(r) => [
            writable && {
              id: "status",
              label: t("fb.bulk_set_status"),
              icon: <CircleDot aria-hidden />,
              items: STATUSES.map((status) => ({
                id: status,
                label: t(`fb.status_${status}` as MessageKey),
                checked: r.status === status,
                onSelect: () => bulk.mutate({ env_id: env.id, ids: [r.id], status }),
              })),
            },
            writable && {
              id: "assign",
              label: t("fb.assign_me"),
              icon: <UserCheck aria-hidden />,
              onSelect: () =>
                bulk.mutate({ env_id: env.id, ids: [r.id], assignee_member_id: me.member.id }),
            },
          ]}
          toolbar={
            <FilterBar filters={filters} className="flex-1">
              <SearchBox search={search} />
            </FilterBar>
          }
          empty={
            <EmptyState
              variant={filtered ? "no-results" : "first-run"}
              title={t("fb.empty")}
              description={t("fb.empty_body")}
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
    </div>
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
    <SelectionBar
      label={t("fb.bulk")}
      count={ids.length}
      clearLabel={t("fb.clear_selection")}
      onClear={onDone}
    >
      <Choice
        label={t("fb.bulk_status")}
        className="h-8"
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
    </SelectionBar>
  );
}
