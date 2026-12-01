// Env overview (08 §2.5 "/", DESIGN.md "Overview pages", 15 §5 views; owner item 3o): the `overview` view, a
// dashboard layout of widget and insight tiles. Ket ships the default (a KPI strip driving one large chart, the top
// events, the top unresolved issues, recent activity); "Customize" (from `md`) edits it in place: add, remove,
// resize and rearrange tiles, then "Save for me" (a personal layout) or "Save for everyone" (`insights:admin`).
// The ⋯ menu resets either, reviews a newer Ket default and copies the view to a dashboard. The range sits top right (`?range=`), the selected
// KPI in `?metric=`. Tiles the member cannot read are left out; each fails on its own.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { BarChart3, ChevronDown, LayoutGrid, Plus, RotateCcw, Sparkles, Type } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { InsightPickerDialog, TextTileDialog } from "@/components/dashboards/dialogs";
import type { TileContext } from "@/components/dashboards/tile";
import { tileName, ViewGrid } from "@/components/dashboards/view-grid";
import { METRICS, WIDGET_NAMES, widgetAllowed } from "@/components/dashboards/widgets";
import { TimeRangePicker, useRange } from "@/components/filter-bar";
import { SaveDialog } from "@/components/insights/dialogs";
import { Page, PageHeader } from "@/components/page";
import { ChartSkeleton, Delayed, NoAccess } from "@/components/states";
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
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { type Dashboard, SIZES, savedRange, sqlVariables, type Tile } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import {
  type DashboardView,
  keepHidden,
  newDefaultTiles,
  newTileId,
  OVERVIEW_FALLBACK,
  type WidgetEntry,
} from "@/lib/views";

export const Route = createFileRoute("/$org/$project/$env/")({ component: Overview });

const VIEW = "overview";

function Overview() {
  const { org, project, env } = Route.useRouteContext();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const readsViews = can(project, "insights:read");
  const admin = can(project, "insights:admin");
  const viewInput = { project_id: project.id, view_key: VIEW };
  // with Ket's default, for the review of a newer one
  const viewQuery = { ...viewInput, include_default: true };
  const viewKey = ["dashboards.view", viewQuery];
  const q = useOpQuery<DashboardView>("dashboards.view", viewQuery, { enabled: readsViews });
  // without the view (no insights:read, an error) Ket's default draws read-only, so the Overview never goes blank
  const fallback = !readsViews || q.isError;
  const view = q.data;
  const [range] = useRange(view ? savedRange(view.variables) : "7d");
  const [draft, setDraft] = useState<Tile[] | null>(null);
  const [dialog, setDialog] = useState<
    "insight" | "text" | "copy" | "review" | { text: Tile } | null
  >(null);
  const editing = draft !== null;
  const saved = fallback ? OVERVIEW_FALLBACK : (view?.tiles ?? []);
  const shown = (list: Tile[]) =>
    list.filter((x) => x.type !== "widget" || widgetAllowed(x, project, org));
  // display only: moves and resizes go back into the whole draft, so a tile left out here is never dropped
  const tiles = shown(draft ?? saved);
  const customize = useRef<HTMLButtonElement>(null);
  const wasEditing = useRef(false);
  useEffect(() => {
    if (wasEditing.current && !editing) customize.current?.focus();
    wasEditing.current = editing;
  }, [editing]);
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
  const put = (v: DashboardView) =>
    qc.setQueryData<DashboardView>(viewKey, (old) => ({
      ...v,
      default: v.default ?? old?.default,
    }));
  const save = useOpMutation<DashboardView>("dashboards.view_save", {
    onError: (e) => toast.error(e),
  });
  const reset = useOpMutation<DashboardView>("dashboards.view_reset", {
    onError: (e) => toast.error(e),
  });
  const create = useOpMutation<Dashboard>("dashboards.create", {
    onSuccess: (d) => {
      toast.success(t("views.copied"));
      void navigate({ href: `${base}/dashboards/${d.id}` });
    },
  });

  const saveAs = (
    scope: "personal" | "project",
    next: Tile[],
    extra: Record<string, unknown> = {},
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
          toast.success(t(scope === "project" ? "views.saved_everyone" : "views.saved_me"));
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

  const ctx: TileContext = {
    envId: env.id,
    timeZone: project.timezone,
    range,
    variables: view?.variables ?? {},
    sqlVariables: sqlVariables(range, view?.variables ?? {}),
    refresh: 0,
  };
  const def = view?.update_available ? view.default : undefined;
  const updates = def ? newDefaultTiles(view?.tiles ?? [], def.tiles) : [];
  const notInDefault = def ? newDefaultTiles(def.tiles, view?.tiles ?? []) : [];
  // a member without insights:admin reviews into a personal copy of the shared layout
  const reviewScope = admin && view?.source === "project" ? "project" : "personal";
  const insightMap = new Map((insights.data?.insights ?? []).map((i) => [i.id, i]));

  return (
    <Page>
      <PageHeader
        title={t("overview.title", { env: env.name })}
        meta={
          view?.source === "personal" ? (
            <Badge variant="secondary">{t("views.personal")}</Badge>
          ) : undefined
        }
        actions={
          <>
            <TimeRangePicker fallback={view ? savedRange(view.variables) : "7d"} />
            {editing ? (
              <AddTileMenu
                widgets={(catalog.data?.widgets ?? []).filter(
                  (w) => w.available && WIDGET_NAMES[w.key],
                )}
                canKpi={(m) =>
                  widgetAllowed(
                    { id: "", type: "widget", widget: "kpi", config: { metric: m }, w: 3, h: 2 },
                    project,
                    org,
                  )
                }
                onInsight={() => setDialog("insight")}
                onText={() => setDialog("text")}
                onWidget={(w, config) =>
                  addTile({
                    type: "widget",
                    widget: w.key,
                    w: w.w,
                    h: w.h,
                    ...(config ? { config } : {}),
                  })
                }
              />
            ) : (
              view &&
              !fallback && (
                <Button
                  ref={customize}
                  variant="outline"
                  className="hidden md:inline-flex"
                  onClick={() => setDraft(view.tiles)}
                >
                  <LayoutGrid aria-hidden />
                  {t("views.customize")}
                </Button>
              )
            )}
          </>
        }
        overflow={
          view && !fallback && !editing ? (
            <>
              {view.source === "personal" && (
                <MenuItem onClick={() => resetTo("personal")}>
                  <RotateCcw aria-hidden />
                  {t("views.reset_mine")}
                </MenuItem>
              )}
              {def && (
                <MenuItem onClick={() => setDialog("review")}>
                  <Sparkles aria-hidden />
                  {t("views.review_default")}
                </MenuItem>
              )}
              {can(project, "insights:write") && (
                <MenuItem onClick={() => setDialog("copy")}>
                  <Plus aria-hidden />
                  {t("views.save_as_dashboard")}
                </MenuItem>
              )}
              {admin && view.project_customized && (
                <>
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => resetTo("project")}>
                    <RotateCcw aria-hidden />
                    {t("views.reset_default")}
                  </MenuItem>
                </>
              )}
            </>
          ) : undefined
        }
      />

      {readsViews && q.isPending ? (
        <Delayed>
          <ChartSkeleton height={240} />
        </Delayed>
      ) : tiles.length === 0 && !editing ? (
        <NoAccess />
      ) : (
        <ViewGrid
          tiles={tiles}
          ctx={ctx}
          insights={insightMap}
          insightsLoading={insights.isPending && needsInsights}
          base={base}
          editing={editing}
          onChange={(next) => setDraft((d) => (d ? keepHidden(next, d, shown(d)) : d))}
          onRemove={removeTile}
          onEditText={(tile) => setDialog({ text: tile })}
        />
      )}

      {editing && (
        <section
          aria-label={t("views.customize")}
          className="sticky bottom-4 z-10 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-xl border bg-popover px-4 py-3 transition-[opacity,translate] duration-200 ease-out starting:translate-y-2 starting:opacity-0 motion-reduce:transition-opacity"
        >
          {(view?.hidden_tiles ?? 0) > 0 && (
            <p className="text-meta text-muted-foreground">
              {t("views.hidden_kept", { n: view?.hidden_tiles ?? 0 })}
            </p>
          )}
          <div className="ms-auto flex flex-wrap items-center gap-2">
            <Button variant="ghost" onClick={() => setDraft(null)} disabled={save.isPending}>
              {t("views.discard")}
            </Button>
            <Button
              variant={admin ? "outline" : "default"}
              loading={save.isPending && save.variables?.scope === "personal"}
              onClick={() => saveAs("personal", draft ?? [])}
            >
              {t("views.save_me")}
            </Button>
            {admin && (
              <Button
                loading={save.isPending && save.variables?.scope === "project"}
                onClick={() => saveAs("project", draft ?? [])}
              >
                {t("views.save_everyone")}
              </Button>
            )}
          </div>
        </section>
      )}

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
                          {tileName(x, x.insight_id ? insightMap.get(x.insight_id) : undefined)}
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
              disabled={save.isPending}
              onClick={() =>
                def &&
                saveAs(reviewScope, def.tiles, {
                  variables: def.variables,
                  base_version: def.version,
                })
              }
            >
              {t("views.replace_default")}
            </Button>
            <Button
              loading={save.isPending}
              onClick={() =>
                view &&
                saveAs(reviewScope, [...view.tiles, ...updates], { base_version: view.version })
              }
            >
              {t(updates.length > 0 ? "views.add_new_tiles" : "views.keep_mine")}
            </Button>
          </DialogFooter>
        </DialogPopup>
      </Dialog>
      <InsightPickerDialog
        open={dialog === "insight"}
        insights={insights.data?.insights ?? []}
        onClose={() => setDialog(null)}
        onPick={async ({ insight, type }) =>
          addTile({
            type,
            insight_id: insight.id,
            ...(type === "stat" ? { w: 3, h: 1 } : SIZES.m),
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
            setDraft((d) =>
              d
                ? d.map((x) =>
                    x.id === editingTile.id ? { ...x, text, title: title || undefined } : x,
                  )
                : d,
            );
          else addTile({ type: "text", text, w: 6, h: 2, ...(title ? { title } : {}) });
        }}
      />
      <SaveDialog
        open={dialog === "copy"}
        title={t("views.save_as_dashboard")}
        name={t("views.copy_name", { name: t("overview.title", { env: env.name }) })}
        description=""
        onClose={() => setDialog(null)}
        onSave={({ name, description }) =>
          create.mutateAsync({
            project_id: project.id,
            name,
            ...(description ? { description } : {}),
            tiles: view?.tiles ?? [],
            variables: view?.variables ?? {},
          })
        }
      />
    </Page>
  );
}

function AddTileMenu({
  widgets,
  canKpi,
  onInsight,
  onText,
  onWidget,
}: {
  widgets: WidgetEntry[];
  canKpi: (metric: string) => boolean;
  onInsight: () => void;
  onText: () => void;
  onWidget: (w: WidgetEntry, config?: Record<string, unknown>) => void;
}) {
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" />}>
        <Plus aria-hidden />
        {t("dash.add_tile")}
        <ChevronDown aria-hidden className="-me-1 opacity-70" />
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-48">
        <MenuItem onClick={onInsight}>
          <BarChart3 aria-hidden />
          {t("dash.add_insight_ellipsis")}
        </MenuItem>
        <MenuItem onClick={onText}>
          <Type aria-hidden />
          {t("dash.add_text_ellipsis")}
        </MenuItem>
        {widgets.length > 0 && (
          <MenuSub>
            <MenuSubTrigger>
              <LayoutGrid aria-hidden />
              {t("views.add_widget")}
            </MenuSubTrigger>
            <MenuSubPopup className="min-w-48">
              {widgets.flatMap((w) =>
                w.key === "kpi"
                  ? METRICS.filter(canKpi).map((m) => (
                      <MenuItem key={`kpi-${m}`} onClick={() => onWidget(w, { metric: m })}>
                        {t("views.widget_kpi_of", { metric: t(`overview.kpi_${m}`) })}
                      </MenuItem>
                    ))
                  : [
                      <MenuItem key={w.key} onClick={() => onWidget(w)}>
                        {t(WIDGET_NAMES[w.key])}
                      </MenuItem>,
                    ],
              )}
            </MenuSubPopup>
          </MenuSub>
        )}
      </MenuPopup>
    </Menu>
  );
}
