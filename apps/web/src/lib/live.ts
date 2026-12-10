// Live boards (26 §16.1): the `live_metrics.stream` subscriptions of a dashboard's tiles and the hook that keeps their
// series current. The server backfills each subscription over the window, then sends the buckets that changed every
// step; a point replaces the point of the same timestamp, and points older than the window are dropped.
import { useEffect, useMemo, useRef, useState } from "react";
import { OPS } from "@/lib/api/ops.gen";
import type { Tile } from "@/lib/dashboards";

export interface LiveSeries {
  labels: Record<string, string>;
  points: [number, number | null][];
}

export interface LiveSub {
  id: string;
  source: "krm" | "otel";
  metric: string;
  agg: string;
  by?: string[];
  matchers?: [string, string, string][];
}

/** Aggregations the stream folds; rate and increase tiles refresh through `obs.tile` instead. */
export const LIVE_AGGS = ["avg", "min", "max", "sum", "count", "last", "p95"];
export const TOP_PROCESS_METRICS = {
  cpu: "process.cpu.utilization",
  memory: "process.memory.usage",
} as const;
export const PROCESS_BY = ["monitor", "process.pid", "process.name"];

type Matcher = [string, string, string];
interface MetricConfig {
  signal?: string;
  source?: string;
  name?: string;
  promql?: string;
  aggregation?: string;
  by?: string[] | string;
  matchers?: Matcher[];
  monitor?: string;
}

/** `${name}` in a matcher value read from the params; a matcher whose param fills it to "" is left out. */
export function fillMatchers(ms: Matcher[] | undefined, params: Record<string, string>): Matcher[] {
  return (ms ?? []).flatMap(([l, op, v]) => {
    const filled = v.replace(/\$\{(\w+)\}/g, (_, k) => params[k] ?? "");
    return filled === "" && v.includes("${") ? [] : [[l, op, filled] as Matcher];
  });
}

const monitorMatcher = (monitor: string | undefined, params: Record<string, string>) =>
  fillMatchers(monitor ? [["monitor", "=~", monitor]] : [], params);

/**
 * The stream subscriptions of the tiles that can stream (node metrics, Ket's own OTel metrics without PromQL, top
 * processes) and the subscription ids of each tile. Ids are short and positional: the server takes 1–32 characters.
 */
export function liveSubs(
  tiles: Pick<Tile, "id" | "type" | "config">[],
  params: Record<string, string>,
): { subs: LiveSub[]; byTile: Record<string, string[]> } {
  const subs: LiveSub[] = [];
  const byTile: Record<string, string[]> = {};
  tiles.forEach((tile, i) => {
    const c = (tile.config ?? {}) as MetricConfig;
    if (tile.type === "metric" && c.name && !c.promql) {
      const krm = c.signal === "krm";
      const agg = c.aggregation ?? (krm ? "avg" : "sum");
      const local = !c.source || c.source === "local" || c.source === "all";
      if (!LIVE_AGGS.includes(agg) || (!krm && (!local || agg === "last" || agg === "p95"))) return;
      const by = typeof c.by === "string" ? [c.by] : c.by;
      const matchers = fillMatchers(c.matchers, params);
      subs.push({
        id: `t${i}`,
        source: krm ? "krm" : "otel",
        metric: c.name,
        agg,
        ...(by?.length ? { by } : {}),
        ...(matchers.length ? { matchers } : {}),
      });
      byTile[tile.id] = [`t${i}`];
    } else if (tile.type === "top_processes") {
      const matchers = monitorMatcher(c.monitor, params);
      const ids = [`t${i}c`, `t${i}m`];
      (["cpu", "memory"] as const).forEach((k, j) => {
        subs.push({
          id: ids[j],
          source: "krm",
          metric: TOP_PROCESS_METRICS[k],
          agg: "last",
          by: PROCESS_BY,
          ...(matchers.length ? { matchers } : {}),
        });
      });
      byTile[tile.id] = ids;
    }
  });
  return { subs, byTile };
}

/** The stream's URL (same origin; the session cookie authenticates an EventSource). */
export function liveUrl(envId: string, subs: LiveSub[], stepS: number, windowS: number): string {
  const path = OPS["live_metrics.stream"][1].replace("{env_id}", encodeURIComponent(envId));
  const q = new URLSearchParams({
    subs: JSON.stringify(subs),
    step_s: String(stepS),
    window_s: String(windowS),
    status: "true",
  });
  return `/api/v1${path}?${q}`;
}

const labelKey = (labels: Record<string, string>) =>
  JSON.stringify(Object.entries(labels).sort(([a], [b]) => a.localeCompare(b)));

/** Upserts changed buckets into series (same labels, same timestamp replaces) and drops points before `oldest`. */
export function mergeSeries(
  into: LiveSeries[],
  changed: LiveSeries[],
  oldest: number,
): LiveSeries[] {
  const by = new Map(into.map((s) => [labelKey(s.labels), new Map(s.points)]));
  const labels = new Map(into.map((s) => [labelKey(s.labels), s.labels]));
  for (const s of changed) {
    const k = labelKey(s.labels);
    if (!by.has(k)) {
      by.set(k, new Map());
      labels.set(k, s.labels);
    }
    const pts = by.get(k) as Map<number, number | null>;
    for (const [ts, v] of s.points) pts.set(ts, v);
  }
  const out: LiveSeries[] = [];
  for (const [k, pts] of by) {
    const points = [...pts].filter(([ts]) => ts >= oldest).sort((a, b) => a[0] - b[0]) as [
      number,
      number | null,
    ][];
    if (points.length) out.push({ labels: labels.get(k) as Record<string, string>, points });
  }
  return out;
}

export type LiveState = "connecting" | "live" | "error" | "paused";

/**
 * Opens the stream while `enabled` and the tab is visible (a hidden tab closes it; showing the tab again reconnects
 * and backfills). Returns the series of every subscription id, a counter bumped on each node status change, the
 * connection state and the server's error message, if any.
 */
export function useLiveMetrics(
  envId: string,
  subs: LiveSub[],
  stepS: number,
  windowS: number,
  enabled: boolean,
) {
  const [series, setSeries] = useState<Record<string, LiveSeries[]>>({});
  const [statusSeq, setStatusSeq] = useState(0);
  const [state, setState] = useState<LiveState>("connecting");
  const [problem, setProblem] = useState<string | null>(null);
  const [visible, setVisible] = useState(
    () => typeof document === "undefined" || document.visibilityState !== "hidden",
  );
  const url = useMemo(() => liveUrl(envId, subs, stepS, windowS), [envId, subs, stepS, windowS]);
  const buffer = useRef<Record<string, LiveSeries[]>>({});

  useEffect(() => {
    const on = () => setVisible(document.visibilityState !== "hidden");
    document.addEventListener("visibilitychange", on);
    return () => document.removeEventListener("visibilitychange", on);
  }, []);

  useEffect(() => {
    if (!enabled || typeof EventSource === "undefined") return;
    if (!visible) return setState("paused");
    buffer.current = {};
    setSeries({});
    setProblem(null);
    setState("connecting");
    let frame = 0;
    const flush = () => {
      frame = 0;
      setSeries({ ...buffer.current });
    };
    const schedule = () => {
      if (!frame) frame = requestAnimationFrame(flush);
    };
    const src = new EventSource(url, { withCredentials: true });
    src.onopen = () => setState("live");
    src.onerror = () => setState(src.readyState === 2 ? "error" : "connecting");
    src.addEventListener("backfill", (msg) => {
      const f = JSON.parse((msg as MessageEvent).data) as { id: string; series: LiveSeries[] };
      buffer.current[f.id] = f.series;
      setState("live");
      schedule();
    });
    src.addEventListener("points", (msg) => {
      const f = JSON.parse((msg as MessageEvent).data) as {
        tiles: { id: string; series: LiveSeries[] }[];
      };
      const oldest = Date.now() - windowS * 1000;
      for (const x of f.tiles)
        buffer.current[x.id] = mergeSeries(buffer.current[x.id] ?? [], x.series, oldest);
      schedule();
    });
    src.addEventListener("status", () => setStatusSeq((n) => n + 1));
    src.addEventListener("error", (msg) => {
      const data = (msg as MessageEvent).data;
      if (!data) return;
      setState("error");
      try {
        setProblem((JSON.parse(data) as { message?: string }).message ?? null);
      } catch {
        // not JSON: the state says enough
      }
    });
    return () => {
      src.close();
      if (frame) cancelAnimationFrame(frame);
    };
  }, [url, enabled, visible, windowS]);

  return { series, statusSeq, state, problem };
}
