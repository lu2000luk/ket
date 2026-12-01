// "Edit chart" of a SQL insight tile: the SQL editor's chart controls over the tile's own result, a live preview, and
// Save (into the insight's viz) or Reset (back to the saved chart).

import { useState } from "react";
import type { TileContext } from "@/components/dashboards/tile";
import { ChartControls, SqlChart, vizLabel } from "@/components/sql/sql-chart";
import { ChartSkeleton, QueryError } from "@/components/states";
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
import { useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { defaultViz, type SqlResult, type Viz, vizKey, vizReady } from "@/lib/sql";
import { errorMessage } from "@/lib/toast";

export function ChartTileDialog({
  edit,
  ctx,
  onClose,
  onSave,
}: {
  /** the tile and its SQL insight; null closes the dialog */
  edit: { tile: Tile; insight: SavedInsight } | null;
  ctx: TileContext;
  onClose: () => void;
  onSave: (viz: Viz) => Promise<unknown>;
}) {
  return (
    <Dialog open={!!edit} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-4xl">
        {edit && <ChartEditor {...edit} ctx={ctx} onClose={onClose} onSave={onSave} />}
      </DialogPopup>
    </Dialog>
  );
}

function ChartEditor({
  tile,
  insight,
  ctx,
  onClose,
  onSave,
}: {
  tile: Tile;
  insight: SavedInsight;
  ctx: TileContext;
  onClose: () => void;
  onSave: (viz: Viz) => Promise<unknown>;
}) {
  // the tile's own query (same key as the tile: the result is usually cached)
  const run = useOpQuery<SqlResult>(
    "insights.run",
    {
      env_id: ctx.envId,
      id: insight.id,
      variables: ctx.sqlVariables,
      ...(ctx.variables.params ? { params: ctx.variables.params } : {}),
    },
    { staleTime: 0, refetchOnWindowFocus: false },
  );
  const [edited, setEdited] = useState<Viz | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const r = run.data;
  const stored = (tile.viz as Viz | undefined) ?? (insight.query as { viz?: Viz }).viz;
  const saved: Viz | null =
    stored && stored.type !== "table"
      ? stored
      : r
        ? (defaultViz(r.columns, r.rows) ?? { type: "bar" })
        : null;
  const active = edited ?? saved;
  const dirty = !!edited && !!saved && vizKey(edited) !== vizKey(saved);

  async function save() {
    if (!active) return;
    setBusy(true);
    setError(null);
    try {
      await onSave(active);
      onClose();
    } catch (e) {
      setError(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("dash.edit_chart")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        {run.isError ? (
          <QueryError error={run.error} retry={() => void run.refetch()} />
        ) : !r || !active ? (
          <ChartSkeleton height={320} />
        ) : (
          <>
            <ChartControls result={r} viz={active} onChange={setEdited} />
            {vizReady(active) ? (
              <SqlChart
                result={r}
                viz={active}
                label={vizLabel(active)}
                height={320}
                timeZone={ctx.timeZone}
              />
            ) : (
              <p className="py-12 text-center text-muted-foreground text-sm">
                {t("sql.chart_hint")}
              </p>
            )}
          </>
        )}
        {!!error && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {errorMessage(error)}
          </p>
        )}
      </DialogPanel>
      <DialogFooter>
        {dirty && (
          <span className="me-auto self-center text-meta text-muted-foreground" aria-live="polite">
            {t("sql.chart_unsaved")}
          </span>
        )}
        {dirty && (
          <Button variant="ghost" onClick={() => setEdited(null)}>
            {t("sql.chart_discard")}
          </Button>
        )}
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        <Button onClick={() => void save()} loading={busy} disabled={!dirty}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </>
  );
}
