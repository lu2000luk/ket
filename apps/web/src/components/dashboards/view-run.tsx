// Batched tile runs (15 §5.8, #285): the widget tiles of a view or dashboard get their data from `dashboards.run`
// instead of each calling its Ops. Viewport first: a tile joins a run when it comes within 400 px of the viewport,
// so the tiles in view go in the first request and the rest follow as they scroll near. Groups still running come
// back as `insights.query_result` handles, polled until done. Widgets read their groups with `useTileRun`.
import { useQueries } from "@tanstack/react-query";
import {
  createContext,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { useApi } from "@/lib/api";
import { batches, type RunGroup, type RunOutput } from "@/lib/views";

/** A tile's data in a run: its groups (running ones replaced by their polled result once done). */
export interface TileRun {
  groups: RunGroup[];
  /** the request that holds this tile has not answered yet */
  pending: boolean;
  /** the whole request failed */
  error: unknown;
  /** the tile could not run (an insight that does not exist, a bad config) */
  tileError?: { code: string; message: string };
  refetch: () => void;
}

interface RunCtx {
  observe: (id: string, el: Element | null) => void;
  tile: (id: string) => TileRun | undefined;
}

const Ctx = createContext<RunCtx | null>(null);

type QResult = { status: string; result?: unknown; error?: { code: string; message: string } };

/** 1 s, 2 s, 4 s, then every 5 s: the n-th wait (n from 0) between polls of a running handle. */
export const pollDelay = (n: number) => Math.min(1000 * 2 ** n, 5000);

/**
 * When to ask a run again that came back with stale groups (swr: the server refreshes them in the background):
 * 3 s, 6 s, 12 s, 24 s, then give up (the stale numbers stay, their age shown). False when nothing is stale.
 */
export const staleRefetch = (data: RunOutput | undefined, n: number): number | false =>
  data && n <= 4 && Object.values(data.groups).some((g) => g.stale) ? 3000 * 2 ** (n - 1) : false;

/** The oldest `computed_at` of a tile's stale groups (what its age line shows), else undefined. */
export function staleSince(groups: RunGroup[] | undefined): string | undefined {
  let at: string | undefined;
  for (const g of groups ?? [])
    if (g.stale && g.computed_at && (!at || g.computed_at < at)) at = g.computed_at;
  return at;
}

export function RunProvider({
  envId,
  id,
  tileIds,
  variables,
  enabled = true,
  children,
}: {
  envId: string;
  /** a `dsh_` id or a view key */
  id: string;
  /** the tiles this run may hold (the widget tiles shown) */
  tileIds: string[];
  variables: Record<string, unknown>;
  enabled?: boolean;
  children: ReactNode;
}) {
  const api = useApi();
  const [asked, setAsked] = useState<string[][]>([]);
  const askedSet = useRef(new Set<string>());
  const queue = useRef(new Set<string>());
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const allowed = useMemo(() => new Set(tileIds), [tileIds]);
  const allowedRef = useRef(allowed);
  allowedRef.current = allowed;

  // the queued tiles go out together, one batch per tick
  const flush = useCallback(() => {
    timer.current = null;
    const ids = [...queue.current].filter(
      (x) => allowedRef.current.has(x) && !askedSet.current.has(x),
    );
    queue.current.clear();
    if (ids.length === 0) return;
    for (const x of ids) askedSet.current.add(x);
    setAsked((prev) => [...prev, ...batches(ids)]);
  }, []);
  const ask = useCallback(
    (tileId: string) => {
      if (askedSet.current.has(tileId)) return;
      queue.current.add(tileId);
      timer.current ??= setTimeout(flush, 0);
    },
    [flush],
  );

  const observer = useRef<IntersectionObserver | null>(null);
  const elements = useRef(new Map<Element, string>());
  useEffect(() => {
    if (typeof IntersectionObserver !== "function") return;
    const io = new IntersectionObserver(
      (entries) => {
        for (const e of entries) {
          const tileId = elements.current.get(e.target);
          if (e.isIntersecting && tileId) ask(tileId);
        }
      },
      { rootMargin: "400px 0px" },
    );
    observer.current = io;
    for (const el of elements.current.keys()) io.observe(el);
    return () => {
      io.disconnect();
      observer.current = null;
    };
  }, [ask]);
  useEffect(
    () => () => {
      if (timer.current) clearTimeout(timer.current);
    },
    [],
  );

  const observe = useCallback(
    (tileId: string, el: Element | null) => {
      if (!el) return;
      elements.current.set(el, tileId);
      // without IntersectionObserver (tests, old browsers) every tile runs at once
      if (observer.current) observer.current.observe(el);
      else if (typeof IntersectionObserver !== "function") ask(tileId);
    },
    [ask],
  );

  // new variables (another range) give every batch a new key: the same tiles run again
  const runs = useQueries({
    queries: asked.map((batch) => ({
      queryKey: ["dashboards.run", { env_id: envId, id, tile_ids: batch, variables }] as const,
      queryFn: ({ signal }: { signal: AbortSignal }) =>
        api.op<RunOutput>(
          "dashboards.run",
          { env_id: envId, id, tile_ids: batch, variables },
          { signal },
        ),
      enabled,
      staleTime: 30_000,
      refetchInterval: (q: { state: { data?: RunOutput; dataUpdateCount: number } }) =>
        staleRefetch(q.state.data, q.state.dataUpdateCount),
      retry: false,
    })),
  });
  const running = useMemo(() => {
    const ids = new Set<string>();
    for (const r of runs)
      for (const g of Object.values(r.data?.groups ?? {}))
        if (g.status === "running" && g.query_id) ids.add(g.query_id);
    return [...ids];
  }, [runs]);
  const polls = useQueries({
    queries: running.map((qid) => ({
      queryKey: ["insights.query_result", { env_id: envId, query_id: qid }] as const,
      queryFn: ({ signal }: { signal: AbortSignal }) =>
        api.op<QResult>("insights.query_result", { env_id: envId, query_id: qid }, { signal }),
      // shortcut: one request per open handle (with backoff); a batched insights.query_result would make it one
      refetchInterval: (q: { state: { data?: QResult; dataUpdateCount: number } }) =>
        q.state.data?.status === "running" || !q.state.data
          ? pollDelay(Math.max(0, q.state.dataUpdateCount - 1))
          : false,
      staleTime: Number.POSITIVE_INFINITY,
      retry: false,
    })),
  });
  const polled = new Map<string, QResult>();
  running.forEach((qid, i) => {
    const d = polls[i]?.data;
    if (d) polled.set(qid, d);
  });

  const tile = (tileId: string): TileRun | undefined => {
    const i = asked.findIndex((b) => b.includes(tileId));
    if (i < 0) return undefined;
    const r = runs[i];
    const entry = r?.data?.tiles.find((x) => x.id === tileId);
    const groups = (entry?.groups ?? []).flatMap((gid) => {
      const g = r?.data?.groups[gid];
      if (!g) return [];
      const p = g.status === "running" && g.query_id ? polled.get(g.query_id) : undefined;
      if (!p || p.status === "running") return [g];
      return [
        p.status === "done"
          ? { ...g, status: "done" as const, result: p.result }
          : {
              ...g,
              status: "failed" as const,
              error: p.error ?? { code: p.status, message: p.status },
            },
      ];
    });
    return {
      groups,
      pending: !!r && r.isPending,
      error: r?.error ?? null,
      tileError: entry?.error,
      refetch: () => void r?.refetch(),
    };
  };

  return <Ctx.Provider value={{ observe, tile }}>{children}</Ctx.Provider>;
}

/** Joins the run when the returned ref's element nears the viewport; the tile's run once asked, else undefined. */
export function useTileRun(tileId: string): {
  ref: (el: Element | null) => void;
  run: TileRun | undefined;
  inRun: boolean;
} {
  const ctx = useContext(Ctx);
  const observe = ctx?.observe;
  const ref = useCallback((el: Element | null) => observe?.(tileId, el), [observe, tileId]);
  return { ref, run: ctx?.tile(tileId), inRun: !!ctx };
}

/** A query-like view of one group, for widgets written against `useOpQuery` results. */
export interface GroupQuery<T> {
  data: T | undefined;
  isPending: boolean;
  isError: boolean;
  error: unknown;
  stale?: boolean;
  computedAt?: string;
  refetch: () => unknown;
}

export function groupQuery<T>(
  run: TileRun | undefined,
  group: RunGroup | undefined,
): GroupQuery<T> {
  const failed = !!run?.error || !!run?.tileError || group?.status === "failed";
  const error =
    run?.error ??
    (run?.tileError || group?.error
      ? Object.assign(new Error((run?.tileError ?? group?.error)?.message), {
          code: (run?.tileError ?? group?.error)?.code,
        })
      : null);
  return {
    data: group?.status === "done" ? (group.result as T) : undefined,
    // a run that answered without this group (a tile not saved yet) has nothing more to wait for
    isPending: !failed && (group ? group.status === "running" : !run || run.pending),
    isError: failed,
    error,
    stale: group?.stale,
    computedAt: group?.computed_at,
    refetch: () => run?.refetch(),
  };
}
