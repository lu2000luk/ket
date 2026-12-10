// Live boards (26 §16.1): while a dashboard is live, one `live_metrics.stream` feeds every tile that can stream (node
// metrics, Ket's own OTel metrics, top processes); node status tiles refetch on each status change and the other
// observability tiles refresh every 10 s. The header control turns live mode on or off (`dashboards.set_live`).
import { Radio } from "lucide-react";
import { createContext, type ReactNode, useContext, useEffect, useMemo, useState } from "react";
import { Choice } from "@/components/data/parts";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { Switch } from "@/components/ui/switch";
import type { Dashboard } from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
import { type LiveSeries, type LiveState, liveSubs, useLiveMetrics } from "@/lib/live";

interface LiveValue {
  /** the series of each of a tile's subscriptions; undefined when the tile does not stream */
  streams: (tileId: string) => LiveSeries[][] | undefined;
  /** bumped on every node status change */
  statusSeq: number;
  /** bumped every 10 s for the observability tiles that do not stream */
  tick: number;
  /** the live window: tiles that do not stream read it too, so every chart shares one x-range */
  windowS: number;
}

const LiveContext = createContext<LiveValue | null>(null);

/** The live values of one tile, or null when the dashboard is not live. */
export function useLiveTile(tileId: string) {
  const v = useContext(LiveContext);
  if (!v) return null;
  return { streams: v.streams(tileId), statusSeq: v.statusSeq, tick: v.tick, windowS: v.windowS };
}

const NON_STREAM_MS = 10_000;

export function LiveProvider({
  dashboard: d,
  envId,
  params,
  onState,
  children,
}: {
  dashboard: Pick<Dashboard, "tiles" | "live" | "live_step" | "live_window_s">;
  envId: string;
  params: Record<string, string>;
  onState?: (s: LiveState, problem: string | null) => void;
  children: ReactNode;
}) {
  const live = !!d.live;
  const paramsKey = JSON.stringify(params);
  // biome-ignore lint/correctness/useExhaustiveDependencies: paramsKey stands for the params
  const plan = useMemo(() => liveSubs(d.tiles, params), [d.tiles, paramsKey]);
  const step = d.live_step ?? 5;
  const window = d.live_window_s ?? 900;
  const stream = useLiveMetrics(envId, plan.subs, step, window, live && plan.subs.length > 0);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    if (!live) return;
    const id = setInterval(() => setTick((n) => n + 1), Math.max(NON_STREAM_MS, step * 1000));
    return () => clearInterval(id);
  }, [live, step]);

  const state: LiveState = plan.subs.length === 0 ? "live" : stream.state;
  useEffect(() => onState?.(state, stream.problem), [onState, state, stream.problem]);

  const value = useMemo<LiveValue | null>(
    () =>
      live
        ? {
            streams: (tileId) => {
              const ids = plan.byTile[tileId];
              if (!ids) return undefined;
              // a subscription not backfilled yet: the tile shows its skeleton
              if (ids.some((id) => !(id in stream.series))) return [];
              return ids.map((id) => stream.series[id]);
            },
            statusSeq: stream.statusSeq,
            tick,
            windowS: window,
          }
        : null,
    [live, plan, stream.series, stream.statusSeq, tick, window],
  );
  return <LiveContext.Provider value={value}>{children}</LiveContext.Provider>;
}

const STEPS = [1, 2, 5, 10, 15, 30, 60];
const WINDOWS = [300, 900, 1800, 3600, 10_800, 21_600];
/** window / step: the points a series holds (the server refuses more) */
export const MAX_LIVE_POINTS = 1000;
const windowLabel = (s: number) =>
  s < 3600 ? t("live_board.minutes", { n: s / 60 }) : t("live_board.hours", { n: s / 3600 });

const STATE_TONE = {
  live: "success",
  connecting: "info",
  paused: "warning",
  error: "error",
} as const;

/** The header control: a live indicator and a popover to turn live mode on or off, with its step and window. */
export function LiveControl({
  dashboard: d,
  canWrite,
  state,
  problem,
  onSave,
}: {
  dashboard: Pick<Dashboard, "live" | "live_step" | "live_window_s">;
  canWrite: boolean;
  state: LiveState;
  problem: string | null;
  onSave: (v: { live: boolean; live_step: number; live_window_s: number }) => void;
}) {
  const step = d.live_step ?? 5;
  const window = d.live_window_s ?? 900;
  const badge = (
    <span aria-live="polite" title={problem ?? undefined}>
      <StatusBadge
        plain
        tone={STATE_TONE[state]}
        label={t(`live_board.state_${state}` as MessageKey)}
      />
    </span>
  );
  if (!canWrite) return d.live ? badge : null;
  const save = (patch: Partial<{ live: boolean; live_step: number; live_window_s: number }>) =>
    onSave({ live: !!d.live, live_step: step, live_window_s: window, ...patch });
  return (
    <Popover>
      <PopoverTrigger
        render={
          <Button
            variant={d.live ? "outline" : "ghost"}
            size="sm"
            aria-label={t("live_board.live")}
          />
        }
      >
        {d.live ? (
          badge
        ) : (
          <>
            <Radio aria-hidden />
            {t("live_board.live")}
          </>
        )}
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-72">
        <PopoverTitle className="sr-only">{t("live_board.live")}</PopoverTitle>
        <div className="flex flex-col gap-4">
          <Field className="flex-row items-center justify-between gap-3">
            <FieldLabel>{t("live_board.live")}</FieldLabel>
            <Switch
              checked={!!d.live}
              onCheckedChange={(v) => save({ live: v })}
              aria-label={t("live_board.live")}
            />
          </Field>
          <div className="grid grid-cols-2 gap-3">
            <Field>
              <FieldLabel>{t("live_board.step")}</FieldLabel>
              <Choice
                label={t("live_board.step")}
                value={String(step)}
                className="w-full"
                options={STEPS.filter((s) => window / s <= MAX_LIVE_POINTS).map((s) => ({
                  value: String(s),
                  label: t("live_board.seconds", { n: s }),
                }))}
                onChange={(v) => save({ live_step: Number(v) })}
              />
            </Field>
            <Field>
              <FieldLabel>{t("live_board.window")}</FieldLabel>
              <Choice
                label={t("live_board.window")}
                value={String(window)}
                className="w-full"
                options={WINDOWS.filter((w) => w / step <= MAX_LIVE_POINTS).map((s) => ({
                  value: String(s),
                  label: windowLabel(s),
                }))}
                onChange={(v) => save({ live_window_s: Number(v) })}
              />
            </Field>
          </div>
          {d.live && problem && <p className="text-destructive text-meta">{problem}</p>}
        </div>
      </PopoverPopup>
    </Popover>
  );
}
