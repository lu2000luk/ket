// Views (15 §5, owner item 3o, #285): a built-in page (`ViewPage`: the Overview, /web, /ai, /ai/spend,
// /revenue) or a band above an area's list (`ViewBand`: /issues, /releases, /feedback, /experiments, /flags)
// drawn from a dashboard layout. Ket ships the default; "Customize" (from `md`) edits it in place: add (insight,
// inline query, catalog widget, text), remove with Undo, resize and rearrange tiles, then "Save for me" (a
// personal layout) or "Save for everyone" (`insights:admin`). The ⋯ menu resets either, reviews a newer Ket
// default, saves the range as the view's default and copies the view to a dashboard. Widget tiles get their data
// from one `dashboards.run` (viewport first, `view-run.tsx`). Tiles the member cannot read are left out.
import { useQueryClient } from "@tanstack/react-query";
import { useNavigate, useRouteContext } from "@tanstack/react-router";
import {
  BarChart3,
  CalendarCheck,
  ChevronDown,
  ChevronRight,
  Code2,
  LayoutGrid,
  Plus,
  RotateCcw,
  Sparkles,
  Type,
} from "lucide-react";
import { type ReactNode, useEffect, useRef, useState } from "react";
import {
  InsightPickerDialog,
  QueryTileDialog,
  TextTileDialog,
} from "@/components/dashboards/dialogs";
import { exportItems } from "@/components/dashboards/export-items";
import type { TileContext } from "@/components/dashboards/tile";
import { tileName, ViewGrid } from "@/components/dashboards/view-grid";
import { RunProvider } from "@/components/dashboards/view-run";
import {
  kpiLabel,
  METRICS,
  useMedia,
  WIDGET_NAMES,
  widgetAllowed,
} from "@/components/dashboards/widgets";
import { type Range, TimeRangePicker, useRange } from "@/components/filter-bar";
import { SaveDialog } from "@/components/insights/dialogs";
import { Page, PageHeader } from "@/components/page";
import { ChartSkeleton, Delayed, NoAccess } from "@/components/states";
import { type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type Dashboard, SIZES, savedRange, sqlVariables, type Tile } from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import {
  bandRows,
  type DashboardView,
  keepHidden,
  newDefaultTiles,
  newTileId,
  type ViewKey,
  type WidgetEntry,
} from "@/lib/views";

const AREAS = [
  "overview",
  "events",
  "issues",
  "releases",
  "activity",
  "web",
  "ai",
  "feedback",
  "experiments",
  "flags",
  "revenue",
  "marketing",
] as const;

type DialogState = "insight" | "text" | "query" | "copy" | "review" | { text: Tile } | null;

/** One view's layout, its edit draft and every save, reset and copy: what a page and a band share. */
function useViewEditor(viewKey: ViewKey, fallback: Tile[] | undefined) {
  const { org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  const qc = useQueryClient();
  const navigate = useNavigate();
  const readsViews = can(project, "insights:read");
  const admin = can(project, "insights:admin");
  const viewInput = { project_id: project.id, view_key: viewKey };
  // with Ket's default, for the review of a newer one
  const viewQuery = { ...viewInput, include_default: true };
  const viewKeyQ = ["dashboards.view", viewQuery];
  const q = useOpQuery<DashboardView>("dashboards.view", viewQuery, { enabled: readsViews });
  // without the view (no insights:read, an error) a page draws Ket's default read-only, so it never goes blank
  const failed = !readsViews || q.isError;
  const view = q.data;
  const [draft, setDraft] = useState<Tile[] | null>(null);
  const [dialog, setDialog] = useState<DialogState>(null);
  const editing = draft !== null;
  const saved = failed ? (fallback ?? []) : (view?.tiles ?? []);
  const shown = (list: Tile[]) =>
    list.filter((x) => x.type !== "widget" || widgetAllowed(x, project, org));
  // display only: moves and resizes go back into the whole draft, so a tile left out here is never dropped
  const tiles = shown(draft ?? saved);
  const needsInsights = editing || tiles.some((x) => x.insight_id);
  const insights = useOpQuery<{ insights: SavedInsight[] }>(
    "insights.list",
    { project_id: project.id },
    { enabled: needsInsights },
  );
  const catalog = useOpQuery<{ widgets: WidgetEntry[] }>(
    "dashboards.widgets",
    { project_id: project.id },
    { enabled: editing },
  );

  // saves and resets answer without Ket's default; it does not change, so keep the one read
  const put = (v: DashboardView) => {
    qc.setQueryData<DashboardView>(viewKeyQ, (old) => ({
      ...v,
      default: v.default ?? old?.default,
    }));
    void qc.invalidateQueries({ queryKey: ["dashboards.run"] });
  };
  const save = useOpMutation<DashboardView>("dashboards.view_save", {
    onError: (e) => toast.error(e),
  });
  const reset = useOpMutation<DashboardView>("dashboards.view_reset", {
    onError: (e) => toast.error(e),
  });
  const create = useOpMutation<Dashboard>("dashboards.create", {
    onSuccess: (d) => {
      toast.success(t("views.copied"));
      void navigate({ href: `/${org.slug}/${project.slug}/${env.slug}/dashboards/${d.id}` });
    },
  });

  const saveAs = (
    scope: "personal" | "project",
    next: Tile[],
    extra: Record<string, unknown> = {},
    done = scope === "project" ? t("views.saved_everyone") : t("views.saved_me"),
  ) =>
    save.mutate(
      {
        ...viewInput,
        scope,
        tiles: next,
        // conditional on the layout last read when it is the one being written
        ...(view?.updated_at && view.source === scope
          ? { expected_updated_at: view.updated_at }
          : {}),
        ...extra,
      },
      {
        onSuccess: (v) => {
          put(v);
          setDraft(null);
          setDialog(null);
          toast.success(done);
        },
      },
    );
  const resetTo = (scope: "personal" | "project") => {
    const before = view;
    reset.mutate(
      { ...viewInput, scope },
      {
        onSuccess: (v) => {
          put(v);
          // the server puts the removed layout back whole, with the tiles this member cannot see
          if (before?.id && before.source === scope)
            toast.undo(
              t(scope === "project" ? "views.reset_default_done" : "views.reset_mine_done"),
              () => save.mutate({ ...viewInput, scope, restore_id: before.id }, { onSuccess: put }),
            );
        },
      },
    );
  };
  const addTile = (tile: Omit<Tile, "id">) =>
    setDraft((d) => (d ? [...d, { ...tile, id: newTileId(d) } as Tile] : d));
  const removeTile = (tile: Tile) => {
    const index = (draft ?? []).findIndex((x) => x.id === tile.id);
    setDraft((d) => (d ? d.filter((x) => x.id !== tile.id) : d));
    toast.undo(t("dash.tile_removed"), () =>
      setDraft((d) => (d ? [...d.slice(0, index), tile, ...d.slice(index)] : d)),
    );
  };
  const def = view?.update_available ? view.default : undefined;
  // a member without insights:admin edits into a personal copy of the shared layout
  const ownScope: "personal" | "project" =
    admin && view?.source !== "personal" ? "project" : "personal";

  return {
    viewKey,
    envId: env.id,
    org,
    project,
    readsViews,
    admin,
    q,
    view,
    failed,
    draft,
    setDraft,
    dialog,
    setDialog,
    editing,
    tiles,
    shown,
    insights,
    needsInsights,
    catalog,
    save,
    reset,
    create,
    saveAs,
    resetTo,
    addTile,
    removeTile,
    def,
    ownScope,
    insightMap: new Map((insights.data?.insights ?? []).map((i) => [i.id, i])),
  };
}
type Editor = ReturnType<typeof useViewEditor>;

/** The "…" menu of a view: resets, the new-default review, the range as default, the dashboard copy, exports. */
function useViewActions(e: Editor, range?: Range): ActionList {
  const api = useApi();
  const { view, admin, project } = e;
  if (!view || e.failed) return [];
  const savedR = savedRange(view.variables);
  return [
    !!range &&
      range !== savedR && {
        id: "save-range",
        label: t("views.save_range"),
        icon: <CalendarCheck aria-hidden />,
        onSelect: () =>
          e.saveAs(
            e.ownScope,
            view.tiles,
            { variables: { ...view.variables, range } },
            t("views.range_saved"),
          ),
      },
    view.source === "personal" && {
      id: "reset-mine",
      label: t("views.reset_mine"),
      icon: <RotateCcw aria-hidden />,
      onSelect: () => e.resetTo("personal"),
    },
    !!e.def && {
      id: "review",
      label: t("views.review_default"),
      icon: <Sparkles aria-hidden />,
      onSelect: () => e.setDialog("review"),
    },
    can(project, "insights:write") && {
      id: "copy",
      label: t("views.save_as_dashboard"),
      icon: <Plus aria-hidden />,
      onSelect: () => e.setDialog("copy"),
    },
    "separator",
    ...exportItems(api, {
      envId: e.envId,
      id: e.viewKey,
      variables: range ? { range } : undefined,
    }),
    admin &&
      view.project_customized && {
        id: "reset-default",
        label: t("views.reset_default"),
        icon: <RotateCcw aria-hidden />,
        destructive: true,
        confirm: "undo",
        onSelect: () => e.resetTo("project"),
      },
  ];
}

/** The bar under the grid while editing: Discard, Save for me, Save for everyone. */
function SaveBar({ e, band }: { e: Editor; band?: boolean }) {
  const over = band && bandRows(e.draft ?? []) > 2;
  return (
    <section
      aria-label={t("views.customize")}
      className="sticky bottom-4 z-10 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border bg-popover px-4 py-3 transition-[opacity,translate] spring-bouncy starting:translate-y-6 starting:opacity-0"
    >
      {over ? (
        <p role="status" className="text-destructive-foreground text-meta">
          {t("views.band_rows")}
        </p>
      ) : (
        (e.view?.hidden_tiles ?? 0) > 0 && (
          <p className="text-meta text-muted-foreground">
            {t("views.hidden_kept", { n: e.view?.hidden_tiles ?? 0 })}
          </p>
        )
      )}
      <div className="ms-auto flex flex-wrap items-center gap-2">
        <Button variant="ghost" onClick={() => e.setDraft(null)} disabled={e.save.isPending}>
          {t("views.discard")}
        </Button>
        <Button
          variant={e.admin ? "outline" : "default"}
          disabled={over}
          loading={e.save.isPending && e.save.variables?.scope === "personal"}
          onClick={() => e.saveAs("personal", e.draft ?? [])}
        >
          {t("views.save_me")}
        </Button>
        {e.admin && (
          <Button
            disabled={over}
            loading={e.save.isPending && e.save.variables?.scope === "project"}
            onClick={() => e.saveAs("project", e.draft ?? [])}
          >
            {t("views.save_everyone")}
          </Button>
        )}
      </div>
    </section>
  );
}

/** The add-tile menu of edit mode: a saved insight, an inline query, a catalog widget by area, text. */
function AddTileMenu({ e }: { e: Editor }) {
  const { project, org } = e;
  const widgets = (e.catalog.data?.widgets ?? []).filter(
    (w) => w.available && WIDGET_NAMES[w.key] && w.key !== "kpi",
  );
  const kpis = METRICS.filter((m) =>
    widgetAllowed(
      { id: "", type: "widget", widget: "kpi", config: { metric: m }, w: 3, h: 2 },
      project,
      org,
    ),
  );
  const add = (w: WidgetEntry) =>
    e.addTile({
      type: "widget",
      widget: w.key,
      w: w.w,
      h: w.h,
      // a strip names its KPIs: the server would otherwise plan every one of them
      ...(w.key === "kpi_strip" ? { config: { metrics: kpis.slice(0, 4) } } : {}),
    });
  const byArea = AREAS.map((a) => ({ a, list: widgets.filter((w) => w.area === a) })).filter(
    (g) => g.list.length > 0,
  );
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" />}>
        <Plus aria-hidden />
        {t("dash.add_tile")}
        <ChevronDown aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-48">
        <MenuItem onClick={() => e.setDialog("insight")}>
          <BarChart3 aria-hidden />
          {t("dash.add_insight_ellipsis")}
        </MenuItem>
        {can(project, "sql:read") && (
          <MenuItem onClick={() => e.setDialog("query")}>
            <Code2 aria-hidden />
            {t("views.add_query_ellipsis")}
          </MenuItem>
        )}
        <MenuItem onClick={() => e.setDialog("text")}>
          <Type aria-hidden />
          {t("dash.add_text_ellipsis")}
        </MenuItem>
        {kpis.length > 0 && e.catalog.data && (
          <MenuSub>
            <MenuSubTrigger>
              <LayoutGrid aria-hidden />
              {t("views.widget_kpi")}
            </MenuSubTrigger>
            <MenuSubPopup className="max-h-96 min-w-48 overflow-y-auto">
              {kpis.map((m) => (
                <MenuItem
                  key={m}
                  onClick={() =>
                    e.addTile({ type: "widget", widget: "kpi", config: { metric: m }, w: 3, h: 2 })
                  }
                >
                  {kpiLabel(m)}
                </MenuItem>
              ))}
            </MenuSubPopup>
          </MenuSub>
        )}
        {byArea.length > 0 && (
          <MenuSub>
            <MenuSubTrigger>
              <LayoutGrid aria-hidden />
              {t("views.add_widget")}
            </MenuSubTrigger>
            <MenuSubPopup className="max-h-96 min-w-56 overflow-y-auto">
              {byArea.map((g, i) => (
                <MenuGroup key={g.a}>
                  {i > 0 && <MenuSeparator />}
                  <MenuGroupLabel>{t(`views.area.${g.a}` as MessageKey)}</MenuGroupLabel>
                  {g.list.map((w) => (
                    <MenuItem key={w.key} onClick={() => add(w)}>
                      {t(WIDGET_NAMES[w.key])}
                    </MenuItem>
                  ))}
                </MenuGroup>
              ))}
            </MenuSubPopup>
          </MenuSub>
        )}
      </MenuPopup>
    </Menu>
  );
}

/** The dialogs of a view: new-default review, insight picker, text, inline query, "Save as dashboard". */
function ViewDialogs({ e, name }: { e: Editor; name: string }) {
  const { view, def, dialog, setDialog } = e;
  const updates = def ? newDefaultTiles(view?.tiles ?? [], def.tiles) : [];
  const notInDefault = def ? newDefaultTiles(def.tiles, view?.tiles ?? []) : [];
  const reviewScope = e.ownScope;
  return (
    <>
      <Dialog open={dialog === "review"} onOpenChange={(o) => !o && setDialog(null)}>
        <DialogPopup className="max-w-md">
          <DialogHeader>
            <DialogTitle>{t("views.review_default")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {[
              { label: t("views.default_new"), list: updates },
              { label: t("views.default_missing"), list: notInDefault },
            ].map(
              (g) =>
                g.list.length > 0 && (
                  <section key={g.label} className="flex flex-col gap-1">
                    <h3 className="font-medium text-meta text-muted-foreground">{g.label}</h3>
                    <ul className="flex flex-col gap-1">
                      {g.list.map((x) => (
                        <li key={x.id}>
                          {tileName(x, x.insight_id ? e.insightMap.get(x.insight_id) : undefined)}
                        </li>
                      ))}
                    </ul>
                  </section>
                ),
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button
              variant="outline"
              disabled={e.save.isPending}
              onClick={() =>
                def &&
                e.saveAs(reviewScope, def.tiles, {
                  variables: def.variables,
                  base_version: def.version,
                })
              }
            >
              {t("views.replace_default")}
            </Button>
            <Button
              loading={e.save.isPending}
              onClick={() =>
                view &&
                e.saveAs(reviewScope, [...view.tiles, ...updates], { base_version: view.version })
              }
            >
              {t(updates.length > 0 ? "views.add_new_tiles" : "views.keep_mine")}
            </Button>
          </DialogFooter>
        </DialogPopup>
      </Dialog>
      <InsightPickerDialog
        open={dialog === "insight"}
        insights={e.insights.data?.insights ?? []}
        onClose={() => setDialog(null)}
        onPick={async ({ insight, type }) =>
          e.addTile({
            type,
            insight_id: insight.id,
            ...(type === "stat" ? { w: 3, h: 1 } : SIZES.m),
          })
        }
      />
      <QueryTileDialog
        open={dialog === "query"}
        onClose={() => setDialog(null)}
        onSave={({ title, query }) =>
          e.addTile({
            type: "query",
            query: { kind: "sql", dialect: "ketql", query } as unknown as Tile["query"],
            ...SIZES.m,
            ...(title ? { title } : {}),
          })
        }
      />
      <TextTileDialog
        open={dialog === "text" || (typeof dialog === "object" && dialog !== null)}
        initial={typeof dialog === "object" && dialog ? dialog.text : undefined}
        onClose={() => setDialog(null)}
        onSave={async ({ title, text }) => {
          const editingTile = typeof dialog === "object" && dialog ? dialog.text : null;
          if (editingTile)
            e.setDraft((d) =>
              d
                ? d.map((x) =>
                    x.id === editingTile.id ? { ...x, text, title: title || undefined } : x,
                  )
                : d,
            );
          else e.addTile({ type: "text", text, w: 6, h: 2, ...(title ? { title } : {}) });
        }}
      />
      <SaveDialog
        open={dialog === "copy"}
        title={t("views.save_as_dashboard")}
        name={t("views.copy_name", { name })}
        description=""
        onClose={() => setDialog(null)}
        onSave={({ name: n, description }) =>
          e.create.mutateAsync({
            project_id: e.project.id,
            name: n,
            ...(description ? { description } : {}),
            tiles: view?.tiles ?? [],
            variables: view?.variables ?? {},
          })
        }
      />
    </>
  );
}

/** The grid of a view, inside its batched run (the widget tiles of the saved layout run in it). */
function ViewTiles({
  e,
  viewKey,
  range,
  href,
  tiles,
}: {
  e: Editor;
  viewKey: ViewKey;
  range: Range;
  href: string;
  tiles: Tile[];
}) {
  const { env, project } = useRouteContext({ from: "/$org/$project/$env" });
  // a window narrowed below `md` mid-edit keeps the draft and the save bar, but the grid stops editing (15 §5.6)
  const md = useMedia("(min-width: 768px)");
  const variables = e.view?.variables ?? {};
  const ctx: TileContext = {
    envId: env.id,
    timeZone: project.timezone,
    range,
    variables,
    sqlVariables: sqlVariables(range, variables),
    refresh: 0,
  };
  const grid = (
    <ViewGrid
      tiles={tiles}
      ctx={ctx}
      insights={e.insightMap}
      insightsLoading={e.insights.isPending && e.needsInsights}
      base={href}
      editing={e.editing && md}
      onChange={(next) => e.setDraft((d) => (d ? keepHidden(next, d, e.shown(d)) : d))}
      onRemove={e.removeTile}
      onEditText={(tile) => e.setDialog({ text: tile })}
    />
  );
  // the read-only fallback has no run: its widgets read their own data
  if (e.failed) return grid;
  const runIds = (e.view?.tiles ?? []).filter((x) => x.type === "widget").map((x) => x.id);
  return (
    <RunProvider envId={env.id} id={viewKey} tileIds={runIds} variables={{ range }}>
      {grid}
    </RunProvider>
  );
}

/** A built-in page drawn from a view (15 §5.2 `page` shape). */
export function ViewPage({
  viewKey,
  title,
  fallback,
  actions,
  banner,
}: {
  viewKey: ViewKey;
  title: string;
  /** Ket's default drawn read-only when the view cannot be read */
  fallback?: Tile[];
  /** page actions before the range (an explorer link) */
  actions?: ReactNode;
  /** a notice between the header and the tiles (the "Running on Railway" banner) */
  banner?: ReactNode;
}) {
  const { org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  const href = `/${org.slug}/${project.slug}/${env.slug}`;
  const e = useViewEditor(viewKey, fallback);
  const { view, editing } = e;
  const defaultRange = view ? savedRange(view.variables) : fallbackRange(viewKey);
  const [range] = useRange(defaultRange);
  const viewActions = useViewActions(e, range);
  // editing needs room: below `md` the Customize action is not rendered (15 §5.6)
  const md = useMedia("(min-width: 768px)");
  const customize = useRef<HTMLButtonElement>(null);
  const wasEditing = useRef(false);
  useEffect(() => {
    if (wasEditing.current && !editing) customize.current?.focus();
    wasEditing.current = editing;
  }, [editing]);
  // without insights:read a page with no fallback has nothing it may show
  if (!e.readsViews && !fallback) return <NoAccess />;

  return (
    <Page>
      <PageHeader
        title={title}
        meta={
          view?.source === "personal" ? (
            <Badge variant="secondary">{t("views.personal")}</Badge>
          ) : undefined
        }
        actions={
          <>
            {!editing && actions}
            <TimeRangePicker fallback={defaultRange} />
            {editing
              ? md && <AddTileMenu e={e} />
              : view &&
                !e.failed &&
                md && (
                  <Button
                    ref={customize}
                    variant="outline"
                    className="hidden md:inline-flex"
                    onClick={() => e.setDraft(view.tiles)}
                  >
                    <LayoutGrid aria-hidden />
                    {t("views.customize")}
                  </Button>
                )}
          </>
        }
        overflow={editing ? undefined : viewActions}
      />
      {!editing && banner}

      {e.readsViews && e.q.isPending ? (
        <Delayed>
          <ChartSkeleton height={240} />
        </Delayed>
      ) : e.tiles.length === 0 && !editing ? (
        <NoAccess />
      ) : (
        <ViewTiles e={e} viewKey={viewKey} range={range} href={href} tiles={e.tiles} />
      )}

      {editing && <SaveBar e={e} />}
      <ViewDialogs e={e} name={title} />
    </Page>
  );
}

const fallbackRange = (key: ViewKey): Range =>
  key === "ai_spend" || key === "feedback" || key === "experiments"
    ? "30d"
    : key === "revenue"
      ? "90d"
      : "7d";

const STORE = (key: string) => `ket:panel:view:${key}`;
const readOpen = (key: string) => {
  try {
    return localStorage.getItem(STORE(key)) !== "closed";
  } catch {
    return true;
  }
};

/**
 * A band above an area's list (15 §5.2 `band` shape): at most two rows of tiles that collapse
 * (`ket:panel:view:<key>`) and leave the list's URL alone. Below `md` it shows its first two tiles and "Show all";
 * editing is not offered there.
 */
export function ViewBand({ viewKey, label }: { viewKey: ViewKey; label: string }) {
  const { org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  const href = `/${org.slug}/${project.slug}/${env.slug}`;
  const e = useViewEditor(viewKey, undefined);
  const viewActions = useViewActions(e);
  const md = useMedia("(min-width: 768px)");
  const [open, setOpen] = useState(() => readOpen(viewKey));
  const [all, setAll] = useState(false);
  const { view, editing } = e;
  // the band is part of the list page: it never blocks or replaces it
  if (!e.readsViews || e.failed || !view || (e.tiles.length === 0 && !editing)) return null;
  const range = savedRange(view.variables);
  const toggle = () => {
    const next = !open;
    setOpen(next);
    try {
      localStorage.setItem(STORE(viewKey), next ? "open" : "closed");
    } catch {
      // private mode: the band still toggles for this visit
    }
  };
  const cut = !md && !all && !editing && e.tiles.length > 2;
  const tiles = cut ? e.tiles.slice(0, 2) : e.tiles;
  const Chevron = open ? ChevronDown : ChevronRight;
  return (
    <section
      aria-label={label}
      data-view-band={viewKey}
      className={cn("flex min-w-0 flex-col gap-3", editing && "pb-2")}
    >
      <div className="flex min-w-0 items-center gap-2">
        <Button
          variant="ghost"
          size="sm"
          className="-ms-2 text-muted-foreground"
          aria-expanded={open || editing}
          onClick={toggle}
          disabled={editing}
        >
          <Chevron aria-hidden />
          {label}
        </Button>
        {view.source === "personal" && <Badge variant="secondary">{t("views.personal")}</Badge>}
        <div className="ms-auto flex items-center gap-2">
          {editing
            ? md && <AddTileMenu e={e} />
            : open && (
                <>
                  {md && (
                    <Button
                      variant="ghost"
                      size="sm"
                      className="hidden md:inline-flex"
                      aria-label={t("views.customize_band", { name: label })}
                      onClick={() => e.setDraft(view.tiles)}
                    >
                      <LayoutGrid aria-hidden />
                      {t("views.customize")}
                    </Button>
                  )}
                  <ActionMenu
                    actions={viewActions}
                    size="icon-sm"
                    label={t("views.band_actions", { name: label })}
                  />
                </>
              )}
        </div>
      </div>
      {(open || editing) && (
        <>
          <ViewTiles e={e} viewKey={viewKey} range={range} href={href} tiles={tiles} />
          {cut && (
            <Button variant="outline" size="sm" className="self-start" onClick={() => setAll(true)}>
              {t("views.show_all", { n: e.tiles.length })}
            </Button>
          )}
        </>
      )}
      {editing && <SaveBar e={e} band />}
      <ViewDialogs e={e} name={label} />
    </section>
  );
}
