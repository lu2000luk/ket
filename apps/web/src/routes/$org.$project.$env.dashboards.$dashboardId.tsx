// `/dashboards/$dashboardId` (08 §2.5, 02 §10.9): the tile grid (12 columns, tiles span their width in twelfths and
// their height in rows; one column of tiles below `lg`), the dashboard's variables (time range in the URL, interval)
// applied to every tile, "Refresh all", "Add tile" (an insight as a chart or a number, text, an action button
// that runs a script's job, or an external query on a Prometheus, Loki or Tempo connector), and per-tile menus to open, refresh, resize, move, edit (text, action, a SQL tile's
// chart) or remove a tile (removal undoable). Layout changes are optimistic with rollback.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  Activity,
  BarChart3,
  ChevronDown,
  FileJson,
  Flame,
  House,
  ListFilter,
  Lock,
  LockOpen,
  Pencil,
  Pin,
  PinOff,
  Plus,
  RefreshCw,
  Save,
  Share2,
  Trash2,
  Type,
  Zap,
} from "lucide-react";
import { type CSSProperties, useCallback, useRef, useState } from "react";
import { AnnotationScope } from "@/components/annotations/context";
import { AnnotationsToggle } from "@/components/annotations/toggle";
import { ActionTileDialog } from "@/components/dashboards/action-tile";
import { ChartTileDialog } from "@/components/dashboards/chart-tile-dialog";
import { InsightPickerDialog, TextTileDialog } from "@/components/dashboards/dialogs";
import { exportItems } from "@/components/dashboards/export-items";
import { ExternalTileDialog } from "@/components/dashboards/external-tile";
import { GrafanaExportDialog } from "@/components/dashboards/grafana-export";
import { LiveControl, LiveProvider } from "@/components/dashboards/live";
import { editableTile, ObsTileDialog } from "@/components/dashboards/obs-tile";
import { ParamsBar, paramStrings } from "@/components/dashboards/params-bar";
import { DashboardTile, GAP_PX, ROW_PX, type TileContext } from "@/components/dashboards/tile";
import { RunProvider } from "@/components/dashboards/view-run";
import { isRange, RANGES, type Range, useRange } from "@/components/filter-bar";
import { EntityIconButton } from "@/components/icons/icon-picker";
import { insightHref } from "@/components/insights/area";
import { ConfirmDialog, SaveDialog } from "@/components/insights/dialogs";
import { FilterList } from "@/components/insights/filters";
import { useVocab } from "@/components/insights/vocab";
import { Page, PageHeader } from "@/components/page";
import { ShareDialog } from "@/components/shares/share-dialog";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import {
  type Dashboard,
  type DashboardVariables,
  layoutOf,
  move,
  readyFilters,
  SIZES,
  savedRange,
  sqlVariables,
  type Tile,
} from "@/lib/dashboards";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { INTERVALS } from "@/lib/insights/ast";
import type { InsightFilter, Interval, SavedInsight } from "@/lib/insights/types";
import type { LiveState } from "@/lib/live";
import { can, envSwitch } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/dashboards/$dashboardId")({
  validateSearch: (
    s: Record<string, unknown>,
  ): { range?: Range; interval?: Interval; annotations?: string } & Record<
    `seg.${string}`,
    string
  > => ({
    ...(isRange(s.range) ? { range: s.range } : {}),
    ...(INTERVALS.includes(s.interval as Interval) ? { interval: s.interval as Interval } : {}),
    ...(typeof s.annotations === "string" ? { annotations: s.annotations } : {}),
    // time heatmap tiles' segment toggles (15 §3.9)
    ...Object.fromEntries(
      Object.entries(s).filter(([k, v]) => k.startsWith("seg.") && typeof v === "string"),
    ),
  }),
  loader: ({ context, params }) =>
    context.queryClient.ensureQueryData(
      opQuery<Dashboard>(context.api, "dashboards.get", {
        project_id: context.project.id,
        id: params.dashboardId,
      }),
    ),
  component: DashboardPage,
});

const getKey = (projectId: string, id: string) => ["dashboards.get", { project_id: projectId, id }];

function DashboardPage() {
  const { project } = Route.useRouteContext();
  const { dashboardId } = Route.useParams();
  const q = useOpQuery<Dashboard>("dashboards.get", { project_id: project.id, id: dashboardId });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <PageSkeleton />;
  return (
    <AnnotationScope dashboardId={dashboardId}>
      <DashboardView dashboard={q.data} />
    </AnnotationScope>
  );
}

function DashboardView({ dashboard: d }: { dashboard: Dashboard }) {
  const { org, project, env, me } = Route.useRouteContext();
  const navigate = useNavigate();
  const search = Route.useSearch();
  const qc = useQueryClient();
  const api = useApi();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canWrite = can(project, "insights:write");
  const canShare = can(project, "dashboards:share");
  const [sharing, setSharing] = useState(false);
  const [range, setRange] = useRange(savedRange(d.variables));
  const interval = search.interval ?? d.variables.interval;
  const [filterRows, setFilters] = useState<InsightFilter[]>(() => d.variables.filters ?? []);
  const filters = readyFilters(filterRows);
  const [params, setParams] = useState(() => paramStrings(d.variables.params));
  const [refreshedAt, setRefreshedAt] = useState(() => Date.now());
  const [refresh, setRefresh] = useState(0);
  const [dialog, setDialog] = useState<
    | "insight"
    | "text"
    | "action"
    | "external"
    | "obs"
    | "rename"
    | "delete"
    | "grafana"
    | { text: Tile }
    | { action: Tile }
    | { external: Tile }
    | { obs: Tile }
    | { chart: Tile }
    | null
  >(null);
  const editing = typeof dialog === "object" && dialog ? dialog : null;
  const insights = useOpQuery<{ insights: SavedInsight[] }>("insights.list", {
    project_id: project.id,
  });
  const byId = new Map((insights.data?.insights ?? []).map((i) => [i.id, i]));
  const key = getKey(project.id, d.id);

  // optimistic: the grid moves at once; a failed save refetches the server's dashboard. Layout saves run one at a
  // time (the latest pending layout goes next) and in-flight reads are cancelled, so a late response or refetch
  // never moves tiles back over a newer optimistic state.
  const put = (next: Dashboard) => {
    void qc.cancelQueries({ queryKey: key });
    qc.setQueryData(key, next);
  };
  const onSaved = (saved: Dashboard) => put(saved);
  const refetch = () => void qc.invalidateQueries({ queryKey: key });
  const pendingLayout = useRef<{ busy: boolean; next?: Tile[] }>({ busy: false });
  const sendLayout = (tiles: Tile[]) => {
    pendingLayout.current = { busy: true };
    void qc.cancelQueries({ queryKey: key });
    layout.mutate({ project_id: project.id, id: d.id, layout: layoutOf(tiles) });
  };
  const layout = useOpMutation<Dashboard>("dashboards.layout_update", {
    onError: (e) => toast.error(e),
    onSettled: (_saved, err) => {
      const next = pendingLayout.current.next;
      pendingLayout.current = { busy: false };
      if (next) sendLayout(next);
      else if (err) refetch();
    },
  });
  const addTile = useOpMutation<Dashboard>("dashboards.add_tile", { onSuccess: onSaved });
  const removeTile = useOpMutation<Dashboard>("dashboards.remove_tile", {
    onError: (e) => {
      refetch();
      toast.error(e);
    },
  });
  const update = useOpMutation<Dashboard>("dashboards.update", { onSuccess: onSaved });
  const setLive = useOpMutation<Dashboard>("dashboards.set_live", {
    onSuccess: onSaved,
    onError: (e) => toast.error(e),
  });
  const [live, setLiveState] = useState<{ state: LiveState; problem: string | null }>({
    state: "connecting",
    problem: null,
  });
  const onLiveState = useCallback(
    (state: LiveState, problem: string | null) => setLiveState({ state, problem }),
    [],
  );
  const updateInsight = useOpMutation<SavedInsight>("insights.update");
  // a tile edit rewrites the whole tile list: build it from a fresh read and make the write conditional on it, so a
  // tile another member added or removed meanwhile is not lost (a race fails with conflict)
  const editTile = async (id: string, patch: Partial<Tile>) => {
    const fresh = await qc.fetchQuery({
      ...opQuery<Dashboard>(api, "dashboards.get", { project_id: project.id, id: d.id }),
      staleTime: 0,
    });
    return update.mutateAsync({
      project_id: project.id,
      id: d.id,
      expected_updated_at: fresh.updated_at,
      tiles: fresh.tiles.map((x) => (x.id === id ? { ...x, ...patch } : x)),
    });
  };
  const variables = useOpMutation<Dashboard>("dashboards.variables_update", {
    onSuccess: (saved) => {
      onSaved(saved);
      toast.success(t("dash.defaults_saved"));
    },
    onError: (e) => toast.error(e),
  });
  // 15 §5.7: this dashboard's tiles and variables become the project's shared Overview
  const asOverview = useOpMutation("dashboards.view_save", {
    onSuccess: (v) => {
      qc.setQueryData(["dashboards.view", { project_id: project.id, view_key: "overview" }], v);
      toast.success(t("views.used_as_overview"));
    },
    onError: (e) => toast.error(e),
  });
  // 15 §5.7: shared pins (everyone's sidebar, insights:admin) and private dashboards (the caller only)
  const share = useOpMutation<Dashboard>("dashboards.update", {
    onSuccess: (saved, input) => {
      onSaved(saved);
      void qc.invalidateQueries({ queryKey: ["dashboards.list"] });
      toast.success(
        t(
          "sidebar" in input
            ? input.sidebar
              ? "views.pinned_everyone"
              : "views.unpinned_everyone"
            : input.private
              ? "views.made_private"
              : "views.made_shared",
        ),
      );
    },
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("dashboards.delete", {
    onSuccess: () => {
      toast.success(t("dash.deleted"));
      void navigate({ href: `${base}/dashboards` });
    },
    onError: (e) => toast.error(e),
  });

  const relayout = (tiles: Tile[]) => {
    put({ ...d, tiles });
    if (pendingLayout.current.busy) pendingLayout.current.next = tiles;
    else sendLayout(tiles);
  };
  const remove = (tile: Tile, index: number) => {
    put({ ...d, tiles: d.tiles.filter((x) => x.id !== tile.id) });
    removeTile.mutate(
      { project_id: project.id, id: d.id, tile_id: tile.id },
      {
        onSuccess: () =>
          toast.undo(t("dash.tile_removed"), () =>
            addTile.mutate(
              { project_id: project.id, id: d.id, tile, index },
              { onError: (e) => toast.error(e) },
            ),
          ),
      },
    );
  };

  const ctx: TileContext = {
    envId: env.id,
    timeZone: project.timezone,
    range,
    variables: { ...d.variables, ...(interval ? { interval } : {}), filters, params },
    sqlVariables: sqlVariables(range, { ...d.variables, interval, filters }, refreshedAt),
    refresh,
    dashboardId: d.id,
    confirmActions: envSwitch(env, "confirm_changes"),
    canRunActions: can(project, "jobs:write"),
  };
  const dirty =
    range !== savedRange(d.variables) ||
    (interval ?? null) !== (d.variables.interval ?? null) ||
    JSON.stringify(filters) !== JSON.stringify(readyFilters(d.variables.filters)) ||
    JSON.stringify(params) !== JSON.stringify(paramStrings(d.variables.params));
  const setInterval = (v: Interval | undefined) =>
    void navigate({
      to: ".",
      replace: true,
      search: ((prev: Record<string, unknown>) => ({ ...prev, interval: v })) as never,
    });

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("nav.dashboards"), href: `${base}/dashboards` },
          { label: d.name, icon: d.icon, kind: "dashboard" },
        ]}
        icon={
          <EntityIconButton
            icon={d.icon}
            kind="dashboard"
            disabled={!canWrite}
            onChange={(icon) => update.mutateAsync({ project_id: project.id, id: d.id, icon })}
          />
        }
        title={d.name}
        description={d.description ?? undefined}
        meta={
          <>
            {d.private && <Badge variant="secondary">{t("views.private")}</Badge>}
            {d.sidebar?.pinned && <Badge variant="secondary">{t("views.pinned")}</Badge>}
            <span>{t("dash.n_tiles", { n: d.tiles.length })}</span>
            <time dateTime={d.updated_at} title={formatDateTime(d.updated_at)}>
              {t("dash.updated_ago", { ago: formatAgo(d.updated_at) })}
            </time>
          </>
        }
        actions={
          <>
            <DashboardFilters rows={filterRows} applied={filters.length} onChange={setFilters} />
            <VariablesMenu
              range={range}
              interval={interval}
              onRange={setRange}
              onInterval={setInterval}
            />
            {canWrite && dirty && (
              <Button
                variant="ghost"
                size="sm"
                loading={variables.isPending}
                onClick={() =>
                  variables.mutate({
                    project_id: project.id,
                    id: d.id,
                    // an unset interval is left out of the JSON: the saved default goes back to auto
                    variables: {
                      ...d.variables,
                      // the saved range replaces a custom date_from/date_to written through the API
                      date_from: undefined,
                      date_to: undefined,
                      range,
                      interval,
                      filters: filters.length ? filters : undefined,
                      ...(Object.keys(params).length ? { params } : {}),
                    } satisfies DashboardVariables,
                  })
                }
              >
                <Save aria-hidden />
                {t("dash.save_defaults")}
              </Button>
            )}
            <AnnotationsToggle />
            <LiveControl
              dashboard={d}
              canWrite={canWrite}
              state={live.state}
              problem={live.problem}
              onSave={(v) => setLive.mutate({ project_id: project.id, id: d.id, ...v })}
            />
            <Button
              variant="outline"
              size="icon"
              aria-label={t("dash.refresh_all")}
              title={t("dash.refresh_all")}
              onClick={() => {
                setRefreshedAt(Date.now());
                setRefresh((n) => n + 1);
              }}
            >
              <RefreshCw aria-hidden />
            </Button>
            {canShare && (
              <Button variant="outline" size="sm" onClick={() => setSharing(true)}>
                <Share2 aria-hidden />
                {t("share.share")}
              </Button>
            )}
            {canWrite && <AddTileMenu onPick={setDialog} />}
          </>
        }
        overflow={[
          canWrite && {
            id: "rename",
            label: t("dash.rename"),
            icon: <Pencil aria-hidden />,
            onSelect: () => setDialog("rename"),
          },
          canWrite &&
            can(project, "insights:admin") &&
            !d.private && {
              id: "pin",
              label: t(d.sidebar?.pinned ? "views.unpin_everyone" : "views.pin_everyone"),
              icon: d.sidebar?.pinned ? <PinOff aria-hidden /> : <Pin aria-hidden />,
              onSelect: () =>
                share.mutate({
                  project_id: project.id,
                  id: d.id,
                  sidebar: d.sidebar?.pinned ? null : { pinned: true },
                }),
            },
          // a pinned dashboard is everyone's: unpin it first; hiding another member's needs insights:admin
          canWrite &&
            (d.private ||
              (!d.sidebar?.pinned &&
                (d.created_by === me.member.id || can(project, "insights:admin")))) && {
              id: "private",
              label: t(d.private ? "views.make_shared" : "views.make_private"),
              icon: d.private ? <LockOpen aria-hidden /> : <Lock aria-hidden />,
              onSelect: () =>
                share.mutate({ project_id: project.id, id: d.id, private: !d.private }),
            },
          canWrite &&
            can(project, "insights:admin") && {
              id: "overview",
              label: t("views.use_as_overview"),
              icon: <House aria-hidden />,
              onSelect: () =>
                asOverview.mutate({
                  project_id: project.id,
                  view_key: "overview",
                  scope: "project",
                  from_dashboard_id: d.id,
                }),
            },
          "separator",
          ...exportItems(api, {
            envId: env.id,
            id: d.id,
            variables: { range, interval, filters },
          }),
          {
            id: "export-grafana",
            label: t("gjson.export"),
            icon: <FileJson aria-hidden />,
            onSelect: () => setDialog("grafana"),
          },
          canWrite && {
            id: "delete",
            label: t("dash.delete"),
            icon: <Trash2 aria-hidden />,
            destructive: true,
            confirm: "dialog",
            onSelect: () => setDialog("delete"),
          },
        ]}
      />

      <ParamsBar
        params={params}
        sources={d.variables.param_sources}
        envId={env.id}
        onChange={setParams}
      />

      {d.tiles.length === 0 ? (
        <div className="rounded-xl border border-dashed">
          <EmptyState
            title={t("dash.no_tiles")}
            description={t("dash.no_tiles_body")}
            action={
              canWrite && (
                <div className="flex flex-wrap justify-center gap-2">
                  <Button variant="outline" onClick={() => setDialog("insight")}>
                    <BarChart3 aria-hidden />
                    {t("dash.add_insight")}
                  </Button>
                  <Button variant="ghost" onClick={() => setDialog("text")}>
                    <Type aria-hidden />
                    {t("dash.add_text")}
                  </Button>
                </div>
              )
            }
          />
        </div>
      ) : (
        <LiveProvider dashboard={d} envId={env.id} params={params} onState={onLiveState}>
          <RunProvider
            envId={env.id}
            id={d.id}
            tileIds={d.tiles.filter((x) => x.type === "widget").map((x) => x.id)}
            variables={{ range, ...(interval ? { interval } : {}), filters }}
          >
            <section
              aria-label={t("dash.tiles")}
              // a heading sits at the bottom of its row: the first one needs no space over it
              className="grid grid-cols-12 lg:auto-rows-(--row) lg:has-[>[data-heading]:first-child]:-mt-12"
              style={{ "--row": `${ROW_PX}px`, gap: `${GAP_PX}px` } as CSSProperties}
            >
              {d.tiles.map((tile, i) => {
                const ins = tile.insight_id ? byId.get(tile.insight_id) : undefined;
                return (
                  <DashboardTile
                    key={tile.id}
                    tile={tile}
                    insight={ins}
                    insightsLoading={insights.isPending}
                    href={ins ? insightHref(base, ins) : undefined}
                    ctx={ctx}
                    actions={{
                      canWrite,
                      first: i === 0,
                      last: i === d.tiles.length - 1,
                      onResize: (size) =>
                        relayout(
                          d.tiles.map((x) =>
                            x.id === tile.id
                              ? {
                                  ...x,
                                  ...(x.type === "stat"
                                    ? { w: SIZES[size].w, h: Math.min(SIZES[size].h, 2) }
                                    : SIZES[size]),
                                }
                              : x,
                          ),
                        ),
                      onMove: (by) => relayout(move(d.tiles, i, by)),
                      onRemove: () => remove(tile, i),
                      onEditText: () => setDialog({ text: tile }),
                      onEditAction: () => setDialog({ action: tile }),
                      onEditExternal: () => setDialog({ external: tile }),
                      onEditObs: () => setDialog({ obs: editableTile(tile) }),
                      onEditChart:
                        canWrite && tile.type === "insight" && ins?.query.kind === "sql"
                          ? () => setDialog({ chart: tile })
                          : undefined,
                    }}
                  />
                );
              })}
            </section>
          </RunProvider>
        </LiveProvider>
      )}

      <InsightPickerDialog
        open={dialog === "insight"}
        insights={insights.data?.insights ?? []}
        onClose={() => setDialog(null)}
        onPick={({ insight, type }) =>
          addTile
            .mutateAsync({
              project_id: project.id,
              id: d.id,
              tile: { type, insight_id: insight.id },
            })
            .catch((e) => {
              toast.error(e);
              throw e;
            })
        }
      />
      <TextTileDialog
        open={dialog === "text" || (!!editing && "text" in editing)}
        initial={editing && "text" in editing ? editing.text : undefined}
        onClose={() => setDialog(null)}
        onSave={async ({ title, text }) => {
          const tile = { type: "text" as const, text, ...(title ? { title } : {}) };
          await (editing && "text" in editing
            ? editTile(editing.text.id, { ...tile, title: title || undefined })
            : addTile.mutateAsync({ project_id: project.id, id: d.id, tile, index: 0 })
          ).catch((e) => {
            toast.error(e);
            refetch();
            throw e;
          });
        }}
      />
      <ActionTileDialog
        open={dialog === "action" || (!!editing && "action" in editing)}
        envId={env.id}
        initial={editing && "action" in editing ? editing.action : undefined}
        onClose={() => setDialog(null)}
        onSave={async ({ title, action }) => {
          const tile = { type: "action" as const, action, ...(title ? { title } : {}) };
          await (editing && "action" in editing
            ? editTile(editing.action.id, { ...tile, title: title || undefined })
            : addTile.mutateAsync({ project_id: project.id, id: d.id, tile })
          ).catch((e) => {
            refetch();
            throw e;
          });
        }}
      />
      <ExternalTileDialog
        open={dialog === "external" || (!!editing && "external" in editing)}
        projectId={project.id}
        initial={editing && "external" in editing ? editing.external : undefined}
        onClose={() => setDialog(null)}
        onSave={async ({ title, config, mode }) => {
          const tile = {
            type: "external" as const,
            config: config as unknown as Record<string, unknown>,
            viz: { mode },
            ...(title ? { title } : {}),
          };
          await (editing && "external" in editing
            ? editTile(editing.external.id, { ...tile, title: title || undefined })
            : addTile.mutateAsync({ project_id: project.id, id: d.id, tile })
          ).catch((e) => {
            toast.error(e);
            refetch();
            throw e;
          });
        }}
      />
      <ObsTileDialog
        open={dialog === "obs" || (!!editing && "obs" in editing)}
        envId={env.id}
        initial={editing && "obs" in editing ? editing.obs : undefined}
        onClose={() => setDialog(null)}
        onSave={async ({ type, title, config, viz }) => {
          const tile = {
            type,
            config: config as Record<string, unknown>,
            viz,
            ...(title ? { title } : {}),
          };
          await (editing && "obs" in editing
            ? editTile(editing.obs.id, { ...tile, title: title || undefined })
            : addTile.mutateAsync({ project_id: project.id, id: d.id, tile })
          ).catch((e) => {
            toast.error(e);
            refetch();
            throw e;
          });
        }}
      />
      <ChartTileDialog
        edit={(() => {
          const tile = editing && "chart" in editing ? editing.chart : null;
          const ins = tile?.insight_id ? byId.get(tile.insight_id) : undefined;
          return tile && ins ? { tile, insight: ins } : null;
        })()}
        ctx={ctx}
        onClose={() => setDialog(null)}
        onSave={async (viz) => {
          if (!editing || !("chart" in editing)) return;
          const tile = editing.chart;
          const ins = tile.insight_id ? byId.get(tile.insight_id) : undefined;
          if (!ins) return;
          // the chart is the insight's: every tile and the SQL editor show it; a tile's own chart gives way
          await updateInsight.mutateAsync({
            project_id: project.id,
            id: ins.id,
            query: { ...ins.query, viz },
          });
          await qc.invalidateQueries({ queryKey: ["insights.list"] });
          if (tile.viz) await editTile(tile.id, { viz: undefined });
          toast.success(t("sql.chart_saved"));
        }}
      />
      <SaveDialog
        open={dialog === "rename"}
        title={t("dash.rename")}
        name={d.name}
        description={d.description ?? ""}
        onClose={() => setDialog(null)}
        onSave={async ({ name, description }) => {
          await update.mutateAsync({ project_id: project.id, id: d.id, name, description });
          setDialog(null);
          toast.success(t("dash.saved"));
        }}
      />
      <ConfirmDialog
        open={dialog === "delete"}
        title={t("dash.delete_title", { name: d.name })}
        body={t("dash.delete_body")}
        action={t("dash.delete")}
        onClose={() => setDialog(null)}
        onConfirm={() => del.mutate({ project_id: project.id, id: d.id })}
      />
      <GrafanaExportDialog
        dashboard={dialog === "grafana" ? d : null}
        envId={env.id}
        onClose={() => setDialog(null)}
      />
      <ShareDialog
        open={sharing}
        onClose={() => setSharing(false)}
        orgId={org.id}
        envId={env.id}
        envName={env.name}
        target={{ type: "dashboard", id: d.id, name: d.name }}
      />
    </Page>
  );
}

/** Dashboard filters: added to every AST tile's own filters and bound as `{filters}` in SQL tiles. */
function DashboardFilters({
  rows,
  applied,
  onChange,
}: {
  rows: InsightFilter[];
  applied: number;
  onChange: (f: InsightFilter[]) => void;
}) {
  const { project, env } = Route.useRouteContext();
  return (
    <Popover>
      <PopoverTrigger render={<Button variant="outline" />}>
        <ListFilter aria-hidden />
        {t("dash.filters")}
        {applied > 0 && (
          <Badge variant="secondary" className="tabular-nums">
            {applied}
          </Badge>
        )}
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-[min(36rem,calc(100vw-2rem))]">
        <PopoverTitle>{t("dash.filters")}</PopoverTitle>
        <p className="mt-1 mb-3 text-meta text-muted-foreground">{t("dash.filters_body")}</p>
        <DashboardFilterList rows={rows} onChange={onChange} project={project} env={env} />
      </PopoverPopup>
    </Popover>
  );
}

// the vocabulary loads once the popover opens (the popup mounts its children lazily)
function DashboardFilterList({
  rows,
  onChange,
  project,
  env,
}: {
  rows: InsightFilter[];
  onChange: (f: InsightFilter[]) => void;
  project: Parameters<typeof useVocab>[0];
  env: Parameters<typeof useVocab>[1];
}) {
  const vocab = useVocab(project, env);
  return <FilterList label={t("dash.filter")} filters={rows} vocab={vocab} onChange={onChange} />;
}

function VariablesMenu({
  range,
  interval,
  onRange,
  onInterval,
}: {
  range: Range;
  interval?: Interval;
  onRange: (r: Range) => void;
  onInterval: (i: Interval | undefined) => void;
}) {
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant="outline"
            aria-label={t("dash.variables_label", {
              range: t(`range.${range}`),
              interval: interval ? t(`sql.interval_${interval}` as MessageKey) : t("dash.auto"),
            })}
          />
        }
      >
        {t(`range.${range}`)}
        {interval && (
          <span className="text-muted-foreground">
            · {t(`sql.interval_${interval}` as MessageKey)}
          </span>
        )}
        <ChevronDown aria-hidden className="-me-1 opacity-70" />
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-48">
        <MenuGroup>
          <MenuGroupLabel>{t("range.title")}</MenuGroupLabel>
          <MenuRadioGroup value={range} onValueChange={(v: string) => onRange(v as Range)}>
            {RANGES.map((r) => (
              <MenuRadioItem key={r} value={r}>
                {t(`range.${r}`)}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuGroup>
        <MenuSeparator />
        <MenuGroup>
          <MenuGroupLabel>{t("insights.interval")}</MenuGroupLabel>
          <MenuRadioGroup
            value={interval ?? "auto"}
            onValueChange={(v: string) => onInterval(v === "auto" ? undefined : (v as Interval))}
          >
            <MenuRadioItem value="auto">{t("dash.auto")}</MenuRadioItem>
            {(["hour", "day", "week", "month"] as const).map((i) => (
              <MenuRadioItem key={i} value={i}>
                {t(`sql.interval_${i}`)}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

function AddTileMenu({
  onPick,
}: {
  onPick: (d: "insight" | "text" | "action" | "external" | "obs") => void;
}) {
  return (
    <Menu>
      <MenuTrigger render={<Button />}>
        <Plus aria-hidden />
        {t("dash.add_tile")}
        <ChevronDown aria-hidden className="-me-1 opacity-70" />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={() => onPick("insight")}>
          <BarChart3 aria-hidden />
          {t("dash.add_insight_ellipsis")}
        </MenuItem>
        <MenuItem onClick={() => onPick("text")}>
          <Type aria-hidden />
          {t("dash.add_text_ellipsis")}
        </MenuItem>
        <MenuItem onClick={() => onPick("action")}>
          <Zap aria-hidden />
          {t("dash.add_action_ellipsis")}
        </MenuItem>
        <MenuItem onClick={() => onPick("obs")}>
          <Activity aria-hidden />
          {t("obs_tile.add_ellipsis")}
        </MenuItem>
        <MenuItem onClick={() => onPick("external")}>
          <Flame aria-hidden />
          {t("ext.add_ellipsis")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}
