// The frame and helpers every catalog widget shares (15 §5.1): the tile panel with its 44 header, "View all",
// the route scope, the live range bounds and a widget's group from the tile's run.
import { Link, useRouteContext } from "@tanstack/react-router";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { type Range, rangeBounds } from "@/components/filter-bar";
import { Panel } from "@/components/page";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { ApiError } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import { groupsOf, type RunGroup } from "@/lib/views";
import { type GroupQuery, groupQuery, type TileRun } from "./view-run";

export const useScope = () => useRouteContext({ from: "/$org/$project/$env" });

export const useBase = () => {
  const { org, project, env } = useScope();
  return `/${org.slug}/${project.slug}/${env.slug}`;
};

export const is403 = (e: unknown) =>
  e instanceof ApiError ? e.status === 403 : (e as { code?: string } | null)?.code === "forbidden";

export const limitOf = (tile: Tile, d: number) =>
  typeof tile.config?.limit === "number" ? tile.config.limit : d;

export const sum = (ys: number[]) => ys.reduce((a, b) => a + b, 0);

const nowMinute = () => Math.floor(Date.now() / 60_000) * 60_000;

/** The range's bounds at the current minute, moving with the clock so an open tab stays live. */
export function useBounds(range: Range) {
  const [minute, setMinute] = useState(nowMinute);
  useEffect(() => {
    const id = setInterval(() => setMinute(nowMinute()), 60_000);
    return () => clearInterval(id);
  }, []);
  // minute-rounded: the query keys stay put across renders
  return useMemo(() => rangeBounds(range, minute), [range, minute]);
}

/** The first group of `op` (matching `where`) of a tile's run, as a query. */
export function useGroup<T>(
  run: TileRun | undefined,
  op: string,
  where?: (input: Record<string, unknown>) => boolean,
): GroupQuery<T> {
  return groupQuery<T>(run, groupsOf(run?.groups ?? [], op, where)[0]);
}

/** This period's and the previous period's group of `op` (the later `from` is this period). */
export function periodGroups(
  run: TileRun | undefined,
  op: string,
  where?: (input: Record<string, unknown>) => boolean,
): [RunGroup | undefined, RunGroup | undefined] {
  const gs = groupsOf(run?.groups ?? [], op, where);
  return [gs[gs.length - 1], gs.length > 1 ? gs[0] : undefined];
}

/** A widget's frame: the tile panel with its 44 header (title, then actions right) and a scrolling body. */
export function WidgetPanel({
  title,
  actions,
  menu,
  children,
}: {
  title: string;
  actions?: ReactNode;
  menu?: ReactNode;
  children: ReactNode;
}) {
  return (
    <Panel className="flex h-full min-h-0 flex-col overflow-hidden">
      <header className="flex h-11 shrink-0 items-center gap-2 ps-4 pe-2">
        <h2 className="min-w-0 truncate text-section" title={title}>
          {title}
        </h2>
        {/* in edit mode the tile's edit controls take this corner */}
        <div className="ms-auto flex shrink-0 items-center gap-1 [[data-tile-edit]_&]:invisible">
          {actions}
          {menu}
        </div>
      </header>
      <div className="flex min-h-0 flex-1 flex-col overflow-auto">{children}</div>
    </Panel>
  );
}

export function ViewAll({ to }: { to: string }) {
  return (
    <Button size="xs" variant="ghost" render={<Link to={to as "/"} />}>
      {t("overview.view_all")}
    </Button>
  );
}

/** The body states of a list widget: error, loading, empty, else the rows. */
export function WidgetState({
  q,
  rows,
  empty,
  skeleton = 5,
  children,
}: {
  q: { isPending: boolean; isError: boolean; error: unknown; refetch: () => unknown };
  rows: number;
  empty: string;
  skeleton?: number;
  children: ReactNode;
}) {
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />;
  if (q.isPending)
    return (
      <div className="px-4 pb-4">
        <ListSkeleton rows={skeleton} />
      </div>
    );
  if (rows === 0)
    return (
      <div className="flex flex-1 items-center justify-center">
        <EmptyState variant="no-results" title={empty} />
      </div>
    );
  return <>{children}</>;
}
