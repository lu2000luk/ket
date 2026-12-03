// `useInsightQuery` (08 §2.6): posts the AST as an async `insights.query`; a query still running after `wait_ms`
// answers a `qry_` handle, polled with `insights.query_result` for progress (rows read of the estimate). Unmount or a
// changed AST aborts the request (TanStack cancels a query nobody observes) and kills the statement with
// `insights.query_cancel`. `refresh()` re-runs once with `refresh: true` (skip the result cache).
// shortcut: polling instead of the `query:<query_id>` socket channel, which needs `/socket` (not built yet).
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useCallback, useRef, useState } from "react";
import { ApiError, useApi } from "@/lib/api";
import { normalize, withViewer } from "./ast";
import type { InsightQuery, InsightResult, QueryProgress } from "./types";

type Handle = {
  query_id: string;
  status: "running" | "done" | "failed" | "cancelled";
  progress?: QueryProgress;
  result?: InsightResult;
  error?: { code?: string; message?: string; details?: Record<string, unknown> };
};

/** The server's first wait before it hands out a handle; progress shows after this (08 §2.6: "> 2 s"). */
export const WAIT_MS = 2000;
const POLL_MS = [250, 500, 1000];

const sleep = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    if (signal.aborted) return reject(signal.reason);
    const t = setTimeout(resolve, ms);
    signal.addEventListener(
      "abort",
      () => {
        clearTimeout(t);
        reject(signal.reason);
      },
      { once: true },
    );
  });

export function insightQueryKey(envId: string, q: InsightQuery) {
  return ["insights.query", { env_id: envId, ...withViewer(normalize(q)) }] as const;
}

export function useInsightQuery(envId: string, q: InsightQuery, opts: { enabled?: boolean } = {}) {
  const api = useApi();
  const qc = useQueryClient();
  const [progress, setProgress] = useState<QueryProgress | null>(null);
  const [cancelled, setCancelled] = useState(false);
  const refreshNext = useRef(false);
  const key = insightQueryKey(envId, q);

  const query = useQuery<InsightResult, Error>({
    queryKey: key,
    enabled: opts.enabled ?? true,
    // live analytics: never stale (08 §2.6); the server cache answers repeats
    staleTime: 0,
    retry: false,
    queryFn: async ({ signal }) => {
      const refresh = refreshNext.current;
      refreshNext.current = false;
      setCancelled(false);
      const first = await api.op<InsightResult | Handle>(
        "insights.query",
        { ...key[1], async: true, wait_ms: WAIT_MS, ...(refresh ? { refresh: true } : {}) },
        // no signal: aborting this wait would drop the handle the server still runs, so it could not be killed
      );
      if (!("query_id" in first && "status" in first)) {
        if (signal.aborted) throw signal.reason;
        return first;
      }

      const query_id = first.query_id;
      const kill = () => {
        void api.op("insights.query_cancel", { env_id: envId, query_id }).catch(() => {});
      };
      if (signal.aborted) {
        kill();
        throw signal.reason;
      }
      signal.addEventListener("abort", kill, { once: true });
      setProgress({});
      try {
        for (let i = 0; ; i++) {
          await sleep(POLL_MS[Math.min(i, POLL_MS.length - 1)], signal);
          const r = await api.op<Handle>(
            "insights.query_result",
            { env_id: envId, query_id },
            { signal },
          );
          if (r.status === "running") setProgress(r.progress ?? {});
          else if (r.status === "done" && r.result) return r.result;
          else
            throw new ApiError(
              r.status === "cancelled" ? 409 : 500,
              r.error?.code ?? r.status,
              r.error?.message ?? r.status,
              r.error?.details,
            );
        }
      } finally {
        signal.removeEventListener("abort", kill);
        setProgress(null);
      }
    },
  });

  const cancel = useCallback(() => {
    setCancelled(true);
    void qc.cancelQueries({ queryKey: key });
  }, [qc, key]);

  const refresh = useCallback(() => {
    refreshNext.current = true;
    void query.refetch();
  }, [query]);

  return { ...query, progress, cancelled: cancelled && !query.isFetching, cancel, refresh };
}
