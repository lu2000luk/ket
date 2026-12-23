// `/annotations` (22 §22): the project's annotations in this environment as a grid with filters, bulk hide, show and
// delete. A row opens the chart range it marks.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  ChartLine,
  Eye,
  EyeOff,
  MessageSquarePlus,
  MessageSquareText,
  Search,
  Trash2,
} from "lucide-react";
import { useEffect, useState } from "react";
import { annotationActions, useAnnotationOps } from "@/components/annotations/actions";
import { annotationTime, useAuthor } from "@/components/annotations/card";
import { type AnnotationsHere, useAnnotationsHere } from "@/components/annotations/context";
import { plainText } from "@/components/annotations/text";
import { type Column, DataGrid } from "@/components/data-grid";
import { SelectionBar } from "@/components/detail";
import { FilterBar, type FilterDef, ToggleChip, useUrlSearch } from "@/components/filter-bar";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Input } from "@/components/ui/input";
import {
  type Annotation,
  type AnnotationKind,
  type AnnotationPage,
  canDelete,
  colorVar,
  KINDS,
  kindIcon,
  kindLabelKey,
  presetFor,
  rangeAround,
} from "@/lib/annotations";
import { invalidateOp, type OpName, useApi } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { defaultQuery } from "@/lib/insights/ast";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const SCOPES = ["project", "dashboard", "insight"] as const;

interface AnnotationSearch {
  kind?: AnnotationKind;
  scope?: (typeof SCOPES)[number];
  q?: string;
  hidden?: boolean;
}

export const Route = createFileRoute("/$org/$project/$env/annotations")({
  validateSearch: (s: Record<string, unknown>): AnnotationSearch => ({
    ...(KINDS.includes(s.kind as AnnotationKind) ? { kind: s.kind as AnnotationKind } : {}),
    ...(SCOPES.includes(s.scope as "project") ? { scope: s.scope as "project" } : {}),
    ...(typeof s.q === "string" && s.q ? { q: s.q } : {}),
    ...(s.hidden === true ? { hidden: true } : {}),
  }),
  head: () => ({ meta: [{ title: `${t("nav.annotations")} · Ket` }] }),
  component: AnnotationsPage,
});

function AnnotationsPage() {
  const { project } = Route.useRouteContext();
  const here = useAnnotationsHere();
  if (!can(project, "insights:read") || !here) return <NoAccess />;
  return <Annotations here={here} />;
}

const PAGE = 100;
/** at a time: a bulk change is one call per annotation */
const PARALLEL = 5;

function Annotations({ here }: { here: AnnotationsHere }) {
  const api = useApi();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const params = Route.useParams();
  const search = Route.useSearch();
  const { set } = useUrlSearch();
  const { project, env, canWrite } = here;
  const ops = useAnnotationOps();
  const author = useAuthor(here);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [asking, setAsking] = useState(false);
  const [busy, setBusy] = useState(false);
  const q = useOpPages<AnnotationPage>(
    "annotations.list",
    {
      project_id: project.id,
      env_id: env.id,
      limit: PAGE,
      ...(search.kind ? { kinds: [search.kind] } : {}),
      ...(search.scope ? { scope: search.scope } : {}),
      ...(search.q ? { q: search.q } : {}),
      ...(search.hidden ? { include_hidden: true } : {}),
    },
    { staleTime: 0 },
  );
  const rows = q.data?.pages.flatMap((p) => p.annotations);
  const list = rows ?? [];
  const chosen = list.filter((a) => selected.has(a.id));
  const all = list.length > 0 && chosen.length === list.length;
  const clear = () => setSelected(new Set());
  const deletable = chosen.filter(canDelete);
  const filtered = Object.keys(search).length > 0;

  /** One call per annotation, a few at a time; what failed stays selected. */
  const bulk = async (name: OpName, targets: Annotation[], done: MessageKey) => {
    setBusy(true);
    const failed = new Set<string>();
    let why: unknown;
    const queue = [...targets];
    await Promise.all(
      Array.from({ length: PARALLEL }, async () => {
        for (let a = queue.shift(); a; a = queue.shift())
          try {
            await api.op(name, { project_id: project.id, id: a.id });
          } catch (e) {
            failed.add(a.id);
            why ??= e;
          }
      }),
    );
    setBusy(false);
    setSelected(failed);
    void invalidateOp(qc, name, { project_id: project.id });
    if (failed.size)
      toast.error(why, t("ann.bulk_failed", { n: failed.size, total: targets.length }));
    else toast.success(t(done, { n: formatNumber(targets.length) }));
  };

  /** The chart range `a` marks: its insight around it, its dashboard back to it, else page views around it. */
  const open = (a: Annotation) => {
    const range = rangeAround(a);
    if (a.scope === "insight" && a.scope_id)
      return navigate({
        to: "/$org/$project/$env/insights/$insightId",
        params: { ...params, insightId: a.scope_id },
        search: range,
      });
    if (a.scope === "dashboard" && a.scope_id)
      return navigate({
        to: "/$org/$project/$env/dashboards/$dashboardId",
        params: { ...params, dashboardId: a.scope_id },
        search: { range: presetFor(a) },
      });
    return navigate({
      to: "/$org/$project/$env/insights/new",
      params,
      search: { kind: "trends", q: { ...defaultQuery("trends"), date_range: range } },
    });
  };
  const envName = (id: string | null) =>
    id === null
      ? t("ann.env_all")
      : (project.environments.find((e) => e.id === id)?.name ?? t("ann.env_other"));

  const filters: FilterDef[] = [
    {
      key: "kind",
      label: t("ann.kind"),
      options: KINDS.map((k) => ({ value: k, label: t(kindLabelKey(k)) })),
    },
    {
      key: "scope",
      label: t("ann.scope"),
      options: SCOPES.map((s) => ({ value: s, label: t(`ann.scope.${s}`) })),
    },
  ];

  const columns: Column<Annotation>[] = [
    {
      id: "text",
      header: canWrite ? (
        <span className="flex items-center gap-3">
          <Checkbox
            aria-label={t("ann.select_all")}
            checked={all}
            indeterminate={chosen.length > 0 && !all}
            onCheckedChange={(on) => setSelected(on ? new Set(list.map((a) => a.id)) : new Set())}
          />
          {t("ann.text")}
        </span>
      ) : (
        t("ann.text")
      ),
      label: t("ann.text"),
      className: "min-w-60",
      title: (a) => plainText(a.text),
      cell: (a) => (
        <span className="flex min-w-0 items-center gap-3">
          {canWrite && (
            <Checkbox
              aria-label={t("ann.select", { text: plainText(a.text).slice(0, 80) })}
              checked={selected.has(a.id)}
              onClick={(e) => e.stopPropagation()}
              onCheckedChange={(on) =>
                setSelected((s) => {
                  const n = new Set(s);
                  if (on === true) n.add(a.id);
                  else n.delete(a.id);
                  return n;
                })
              }
            />
          )}
          <span className="min-w-0 truncate font-medium">{plainText(a.text)}</span>
          <AnnotationState a={a} />
        </span>
      ),
    },
    {
      id: "kind",
      header: t("ann.kind"),
      cell: (a) => {
        const Icon = kindIcon(a.kind);
        return (
          <span className="flex items-center gap-1.5 whitespace-nowrap">
            <Icon aria-hidden className="size-4" style={{ color: colorVar(a.color) }} />
            {t(kindLabelKey(a.kind))}
          </span>
        );
      },
    },
    {
      id: "time",
      header: t("ann.time"),
      className: "whitespace-nowrap",
      title: (a) => formatAgo(a.starts_at),
      cell: (a) => (
        <time dateTime={a.starts_at} className="tabular-nums">
          {annotationTime(a)}
        </time>
      ),
    },
    {
      id: "scope",
      header: t("ann.scope"),
      // nearly always the same: the text gets the room first
      className: "whitespace-nowrap max-2xl:hidden",
      cell: (a) => t(`ann.scope.${a.scope}`),
    },
    {
      id: "env",
      header: t("ann.env"),
      className: "whitespace-nowrap max-lg:hidden",
      cell: (a) => envName(a.env_id),
    },
    {
      id: "author",
      header: t("ann.author"),
      className: "max-w-40 max-2xl:hidden",
      title: (a) => a.created_by ?? undefined,
      cell: (a) =>
        author(a) ?? <span className="text-muted-foreground">{t("ann.source.auto")}</span>,
    },
  ];

  const add = canWrite && (
    <Button onClick={() => here.write()}>
      <MessageSquarePlus aria-hidden />
      {t("ann.add")}
    </Button>
  );
  // over the filters, not above them: selecting a row moves nothing
  const bar = canWrite && chosen.length > 0 && (
    <div className="sticky top-2 z-20 h-0">
      <div className="-translate-y-2 spring-bouncy transition-[translate,opacity] starting:-translate-y-4 starting:opacity-0">
        <SelectionBar
          label={t("ann.bulk")}
          count={chosen.length}
          clearLabel={t("ann.clear_selection")}
          onClear={clear}
        >
          {chosen.some((a) => !a.hidden) && (
            <Button
              size="sm"
              variant="outline"
              disabled={busy}
              onClick={() =>
                void bulk(
                  "annotations.hide",
                  chosen.filter((a) => !a.hidden),
                  "ann.bulk_hidden",
                )
              }
            >
              <EyeOff aria-hidden />
              {t("ann.hide_n")}
            </Button>
          )}
          {chosen.some((a) => a.hidden) && (
            <Button
              size="sm"
              variant="outline"
              disabled={busy}
              onClick={() =>
                void bulk(
                  "annotations.unhide",
                  chosen.filter((a) => a.hidden),
                  "ann.bulk_shown",
                )
              }
            >
              <Eye aria-hidden />
              {t("ann.show_n")}
            </Button>
          )}
          <Button
            size="sm"
            variant="destructive-outline"
            disabled={busy || deletable.length === 0}
            title={deletable.length === 0 ? t("ann.delete_none") : undefined}
            onClick={() => setAsking(true)}
          >
            <Trash2 aria-hidden />
            {t("ann.delete_n")}
          </Button>
        </SelectionBar>
      </div>
    </div>
  );
  return (
    <Page>
      <PageHeader
        title={t("nav.annotations")}
        actions={add && <HideWhenEmpty>{add}</HideWhenEmpty>}
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <div>
          {bar}
          <DataGrid
            id="annotations"
            label={t("nav.annotations")}
            columns={columns}
            rows={rows}
            rowKey={(a) => a.id}
            loading={q.isPending}
            paging={q}
            onOpen={(a) => void open(a)}
            rowActions={(a) => [
              {
                id: "open",
                label: t("ann.open_chart"),
                icon: <ChartLine aria-hidden />,
                onSelect: () => void open(a),
              },
              ...annotationActions(a, here, ops),
            ]}
            rowActionsLabel={(a) => plainText(a.text).slice(0, 80)}
            toolbar={
              <div inert={!!bar} className="contents">
                <FilterBar
                  filters={filters}
                  className="flex-1"
                  end={
                    <ToggleChip
                      pressed={!!search.hidden}
                      onPressedChange={(on) => set({ hidden: on || undefined })}
                    >
                      {t("ann.include_hidden")}
                    </ToggleChip>
                  }
                >
                  <SearchBox
                    key={search.q ?? ""}
                    value={search.q ?? ""}
                    onChange={(v) => set({ q: v })}
                  />
                </FilterBar>
              </div>
            }
            empty={
              filtered ? (
                <EmptyState
                  variant="no-results"
                  title={t("ann.none_match")}
                  action={
                    <Button
                      size="sm"
                      variant="outline"
                      onClick={() =>
                        set({ kind: undefined, scope: undefined, q: undefined, hidden: undefined })
                      }
                    >
                      {t("filter.clear_all")}
                    </Button>
                  }
                />
              ) : (
                <EmptyState
                  firstRun
                  icon={<MessageSquareText aria-hidden />}
                  title={t("ann.none")}
                  description={t("ann.none_body")}
                  action={add}
                />
              )
            }
          />
        </div>
      )}
      <ConfirmDialog
        open={asking}
        onOpenChange={setAsking}
        title={
          deletable.length === 1
            ? t("ann.delete_title_one")
            : t("ann.delete_title", { n: formatNumber(deletable.length) })
        }
        description={
          <>
            {t("ann.delete_body")}
            {deletable.length < chosen.length &&
              ` ${t("ann.delete_body_skip", { n: chosen.length - deletable.length })}`}
          </>
        }
        confirmLabel={t("ann.delete")}
        onConfirm={() => bulk("annotations.delete", deletable, "ann.bulk_deleted")}
      />
    </Page>
  );
}

/** Why a row is on no chart. */
function AnnotationState({ a }: { a: Annotation }) {
  if (a.visible) return null;
  const label = a.grafana.some((g) => g.deleted)
    ? "ann.status_grafana_deleted"
    : a.hidden
      ? "ann.status_hidden"
      : "ann.status_kind_off";
  return <StatusBadge tone="neutral" label={t(label)} className="shrink-0" />;
}

/** Filters as you type, once the typing pauses. */
function SearchBox({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const [text, setText] = useState(value);
  useEffect(() => {
    if (text === value) return;
    const h = setTimeout(() => onChange(text.trim()), 300);
    return () => clearTimeout(h);
  }, [text, value, onChange]);
  return (
    <div className="relative">
      <Search
        aria-hidden
        className="pointer-events-none absolute start-2 top-1/2 z-10 size-3.5 -translate-y-1/2 text-muted-foreground"
      />
      <Input
        type="search"
        size="sm"
        aria-label={t("ann.search")}
        placeholder={t("ann.search")}
        value={text}
        maxLength={200}
        onChange={(e) => setText(e.target.value)}
        className="w-48 [&_input]:ps-7"
      />
    </div>
  );
}
