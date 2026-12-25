// The area blocks of the widget catalog (15 §5.1, #285): web (pages, entry/exit, sources, devices, locations,
// vitals, goals, live visitors), AI (spend windows, spend by a dimension, top models, provider health), releases,
// feedback, experiments, flags, revenue movements and the onboarding checklist. Each draws its tile's
// `dashboards.run` groups (`view-run.tsx`); only live visitors and the checklist also call their Ops themselves
// (live visitors refresh every 15 s; the checklist reads what the project has set up).
import { Link } from "@tanstack/react-router";
import { CheckCircle2, Circle } from "lucide-react";
import { type ReactNode, useState } from "react";
import { BarList, type BarRow } from "@/components/charts/bar-list";
import {
  fmtCompact,
  fmtMicros,
  fmtMicrosCompact,
  fmtNumber,
  fmtRatio,
} from "@/components/charts/format";
import { Sparkline } from "@/components/charts/sparkline";
import type { Range } from "@/components/filter-bar";
import { KpiCard } from "@/components/kpi";
import { money, platformName, roas, type SpendReport } from "@/components/marketing/ad-spend";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import { groupTotals, type SpendRow } from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
import type { Tile } from "@/lib/dashboards";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { countryLabel } from "@/lib/ua";
import type { GroupQuery, TileRun } from "./view-run";
import {
  limitOf,
  sum,
  useBase,
  useGroup,
  useScope,
  ViewAll,
  WidgetPanel,
  WidgetState,
} from "./widget-parts";

/** Names of the area widgets the dashboard draws (the catalog's others stay out of the add-tile menu). */
export const AREA_WIDGETS: Record<string, MessageKey> = {
  "onboarding.checklist": "views.widget.onboarding",
  "releases.health": "views.widget.releases_health",
  "web.pages": "views.widget.web_pages",
  "web.entry_exit": "views.widget.web_entry_exit",
  "web.sources": "views.widget.web_sources",
  "web.devices": "views.widget.web_devices",
  "web.locations": "views.widget.web_locations",
  "web.vitals": "views.widget.web_vitals",
  "web.goals": "views.widget.web_goals",
  "web.live": "views.widget.web_live",
  "ai.spend_by": "views.widget.ai_spend_by",
  "ai.spend_windows": "views.widget.ai_spend_windows",
  "ai.errors_by_provider": "views.widget.ai_providers",
  "ai.top_models": "views.widget.ai_top_models",
  "feedback.sentiment": "views.widget.feedback_sentiment",
  "feedback.recent": "views.widget.feedback_recent",
  "experiments.running": "views.widget.experiments_running",
  "flags.recent_changes": "views.widget.flags_recent",
  "flags.stale": "views.widget.flags_stale",
  "revenue.movements": "views.widget.revenue_movements",
  "ad_spend.roas": "views.widget.ad_spend_roas",
  "cap.overview": "views.widget.cap_overview",
  "cap.countries": "views.widget.cap_countries",
  "uptime.monitors": "views.widget.uptime_monitors",
};

/** The permission each area widget needs (as `Ket.Insights.Widgets`). */
const AREA_PERM: Record<string, string> = {
  "onboarding.checklist": "projects:read",
  "releases.health": "releases:read",
  "ai.spend_by": "ai:read",
  "ai.spend_windows": "ai:read",
  "ai.errors_by_provider": "ai:read",
  "ai.top_models": "ai:read",
  "feedback.sentiment": "feedback:read",
  "feedback.recent": "feedback:read",
  "experiments.running": "experiments:read",
  "flags.recent_changes": "flags:read",
  "flags.stale": "flags:read",
  "ad_spend.roas": "ad_spend:read",
};

export const areaAllowed = (key: string, project: { permissions: string[] }) =>
  !!AREA_WIDGETS[key] && can(project, AREA_PERM[key] ?? "insights:read");

/** The switchable breakdowns of the web tables: config `by` → `insights.web` table. */
const WEB_TABLES: Record<string, Record<string, string>> = {
  "web.pages": { pages: "pages" },
  "web.entry_exit": { entry: "entry_pages", exit: "exit_pages" },
  "web.sources": { referrers: "referrers", channels: "channel_types", utm: "utm_sources" },
  "web.devices": { device: "device_types", browser: "browsers", os: "os" },
  "web.locations": { country: "countries", region: "regions", city: "cities" },
};

type Row = Record<string, string | number | null>;
type Props = {
  tile: Tile;
  title: string;
  menu?: ReactNode;
  run: TileRun | undefined;
  range: Range;
};

export function AreaWidget(props: Props): ReactNode {
  const w = props.tile.widget ?? "";
  if (WEB_TABLES[w]) return <WebTable {...props} />;
  switch (w) {
    case "web.vitals":
      return <WebVitals {...props} />;
    case "web.goals":
      return <WebGoals {...props} />;
    case "web.live":
      return <WebLive {...props} />;
    case "ai.spend_by":
    case "ai.top_models":
      return <SpendBy {...props} />;
    case "ai.spend_windows":
      return <SpendWindows {...props} />;
    case "ai.errors_by_provider":
      return <ProviderHealth {...props} />;
    case "releases.health":
      return <ReleasesHealth {...props} />;
    case "feedback.sentiment":
      return <FeedbackSentiment {...props} />;
    case "feedback.recent":
      return <FeedbackRecent {...props} />;
    case "experiments.running":
      return <ExperimentsRunning {...props} />;
    case "flags.recent_changes":
      return <FlagsRecent {...props} />;
    case "flags.stale":
      return <FlagsStale {...props} />;
    case "revenue.movements":
      return <RevenueMovements {...props} />;
    case "ad_spend.roas":
      return <AdSpendRoas {...props} />;
    case "cap.overview":
      return <CapOverview {...props} />;
    case "cap.countries":
      return <CapCountries {...props} />;
    case "uptime.monitors":
      return <UptimeMonitors {...props} />;
    case "onboarding.checklist":
      return <Onboarding {...props} />;
    default:
      return null;
  }
}

/** A widget's body for one group: error, loading, empty or the bars. */
function Bars({
  q,
  rows,
  label,
  empty,
  format,
}: {
  q: GroupQuery<unknown>;
  rows: BarRow[];
  label: string;
  empty: string;
  format?: (n: number) => string;
}) {
  return (
    <WidgetState q={q} rows={rows.length} empty={empty}>
      <div className="px-2 pb-2">
        <BarList rows={rows} label={label} format={format} />
      </div>
    </WidgetState>
  );
}

/** A view-mode switch in a widget's header (the breakdown it shows). */
function Switch<T extends string>({
  value,
  options,
  label,
  onChange,
}: {
  value: T;
  options: { value: T; label: string }[];
  label: string;
  onChange: (v: T) => void;
}) {
  return (
    <SegmentedControl size="sm" aria-label={label} role="group">
      {options.map((o) => (
        <SegmentedControlItem
          key={o.value}
          aria-pressed={o.value === value}
          data-pressed={o.value === value ? "" : undefined}
          onClick={() => onChange(o.value)}
        >
          {o.label}
        </SegmentedControlItem>
      ))}
    </SegmentedControl>
  );
}

// ---- web ----

const webLabel = (v: unknown) => (v === "" || v == null ? t("web.direct") : String(v));
const webValue = (r: Row) => {
  for (const k of ["visitors", "pageviews", "sessions", "count"])
    if (typeof r[k] === "number") return r[k] as number;
  return null;
};

function WebTable({ tile, title, menu, run }: Props) {
  const base = useBase();
  const tables = WEB_TABLES[tile.widget ?? ""];
  const keys = Object.keys(tables);
  const [by, setBy] = useState(
    typeof tile.config?.by === "string" && tables[tile.config.by] ? tile.config.by : keys[0],
  );
  const q = useGroup<{ tables?: Record<string, Row[]> }>(run, "insights.web");
  const rows = (q.data?.tables?.[tables[by]] ?? []).slice(0, limitOf(tile, 10));
  return (
    <WidgetPanel
      title={title}
      menu={menu}
      actions={
        keys.length > 1 ? (
          <Switch
            value={by}
            label={title}
            options={keys.map((k) => ({ value: k, label: t(`views.by.${k}` as MessageKey) }))}
            onChange={setBy}
          />
        ) : (
          <ViewAll to={`${base}/web/explore`} />
        )
      }
    >
      <Bars
        q={q}
        label={title}
        empty={t("insights.no_data")}
        rows={rows.map((r) => ({ label: webLabel(r.value), value: webValue(r) }))}
      />
    </WidgetPanel>
  );
}

const VITALS = ["lcp", "inp", "cls", "fcp", "ttfb"] as const;
interface Vital {
  p75: number | null;
  rating: "good" | "needs_improvement" | "poor" | null;
}

function WebVitals({ title, menu, run }: Props) {
  const q = useGroup<{
    vitals?: Partial<Record<(typeof VITALS)[number], Vital>>;
    meta?: { aggregate_only?: boolean };
  }>(run, "insights.web");
  const v = q.data?.vitals ?? {};
  const shown = VITALS.filter((k) => v[k]?.p75 != null);
  return (
    <WidgetPanel title={title} menu={menu}>
      <WidgetState
        q={q}
        rows={shown.length}
        empty={
          q.data?.meta?.aggregate_only
            ? t("source.aggregate_only_what", { what: t("web.vitals") })
            : t("insights.no_data")
        }
      >
        <dl className="divide-y px-4 pb-2">
          {shown.map((k) => {
            const m = v[k] as Vital;
            const n = m.p75 as number;
            return (
              <div key={k} className="flex min-w-0 items-center gap-3 py-2">
                <dt className="min-w-0 flex-1 truncate text-body">
                  {t(`web.vital.${k}` as MessageKey)}
                </dt>
                <dd className="flex shrink-0 items-center gap-2">
                  <span className="whitespace-nowrap font-medium tabular-nums">
                    {k === "cls" ? fmtNumber(n) : t("web.ms", { n: fmtCompact(Math.round(n)) })}
                  </span>
                  {m.rating && (
                    <Badge
                      variant={
                        m.rating === "good" ? "success" : m.rating === "poor" ? "error" : "warning"
                      }
                    >
                      {t(`web.rating.${m.rating}` as MessageKey)}
                    </Badge>
                  )}
                </dd>
              </div>
            );
          })}
        </dl>
      </WidgetState>
    </WidgetPanel>
  );
}

function WebGoals({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{
    overview?: { goals?: { name: string; conversions: number; conversion_rate: number | null }[] };
  }>(run, "insights.web");
  const goals = (q.data?.overview?.goals ?? []).slice(0, limitOf(tile, 10));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/web/explore`} />}>
      {q.data && goals.length === 0 ? (
        <div className="flex flex-1 items-center justify-center">
          <EmptyState variant="no-results" title={t("views.no_goals")} />
        </div>
      ) : (
        <Bars
          q={q}
          label={title}
          empty={t("views.no_goals")}
          rows={goals.map((g) => ({
            label: g.name,
            value: g.conversions,
            note: fmtRatio(g.conversion_rate),
          }))}
        />
      )}
    </WidgetPanel>
  );
}

function WebLive({ title, menu, run }: Props) {
  const { env } = useScope();
  const first = useGroup<{ visitors: number; pageviews: number; pages?: Row[] }>(
    run,
    "insights.web_live",
  );
  // refreshes every 15 s on its own; the run's answer is the first paint
  const live = useOpQuery<{ visitors: number; pageviews: number; pages?: Row[] }>(
    "insights.web_live",
    { env_id: env.id },
    { staleTime: 0, refetchInterval: 15_000, initialData: first.data, enabled: !!first.data },
  );
  const d = live.data ?? first.data;
  return (
    <WidgetPanel title={title} menu={menu}>
      {first.isError ? (
        <QueryError error={first.error} retry={() => first.refetch()} className="m-3" />
      ) : (
        <div className="flex flex-1 flex-wrap items-center gap-x-8 gap-y-2 px-4 pb-3">
          <span className="flex items-baseline gap-2">
            <span className="relative flex size-2 self-center" aria-hidden>
              <span className="absolute inline-flex size-full rounded-full bg-success opacity-60 motion-safe:animate-ping" />
              <span className="relative inline-flex size-2 rounded-full bg-success" />
            </span>
            {d ? (
              <span className="font-medium text-2xl tabular-nums">{fmtNumber(d.visitors)}</span>
            ) : (
              <Skeleton className="h-8 w-12" />
            )}
            <span className="text-meta text-muted-foreground">{t("views.live_visitors")}</span>
          </span>
          {d && (
            <span className="min-w-0 truncate text-meta text-muted-foreground">
              {t("web.live_detail", {
                pageviews: fmtNumber(d.pageviews),
                page: String(d.pages?.[0]?.value ?? "–"),
              })}
            </span>
          )}
        </div>
      )}
    </WidgetPanel>
  );
}

// ---- AI ----

function SpendBy({ tile, title, menu, run }: Props) {
  const { org, project, env } = useScope();
  const models = tile.widget === "ai.top_models";
  const by = models ? "model" : String(tile.config?.by ?? "model");
  const q = useGroup<{ rows?: SpendRow[] }>(run, "ai_spend.query", (i) => i.group_by === by);
  const totals = groupTotals(q.data?.rows ?? [], t("views.none")).slice(0, limitOf(tile, 10));
  const name = tile.title || (models ? title : t(`views.spend_by.${by}` as MessageKey));
  return (
    <WidgetPanel
      title={name}
      menu={menu}
      actions={<ViewAll to={`/${org.slug}/${project.slug}/${env.slug}/ai/spend/explore`} />}
    >
      <Bars
        q={q}
        label={name}
        empty={t("insights.no_data")}
        format={models ? fmtCompact : (n) => fmtMicros(n)}
        rows={totals.map((r) => ({
          label: r.group,
          value: models ? r.requests : r.cost,
          note: models ? fmtMicros(r.cost) : t("views.requests_n", { n: fmtCompact(r.requests) }),
        }))}
      />
    </WidgetPanel>
  );
}

interface SpendWindow {
  cost_micros?: number;
  requests?: number;
}

function SpendWindows({ title, menu, run }: Props) {
  const q = useGroup<{ windows?: Record<string, SpendWindow> }>(run, "ai_spend.current");
  const windows = (["hour", "day", "week", "month"] as const).filter((w) => q.data?.windows?.[w]);
  return (
    <WidgetPanel title={title} menu={menu}>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="m-3" />
      ) : (
        <div className="grid grid-cols-2 gap-3 px-4 pb-4 md:grid-cols-4">
          {(q.isPending ? (["hour", "day", "week", "month"] as const) : windows).map((w) => {
            const s = q.data?.windows?.[w];
            return (
              <KpiCard
                key={w}
                label={t(`views.window.${w}` as MessageKey)}
                value={s?.cost_micros}
                format={(n) => fmtMicros(n)}
                exact={(n) => fmtMicros(n)}
                loading={q.isPending}
                compare={false}
                footer={
                  s && (
                    <span className="text-meta text-muted-foreground tabular-nums">
                      {t("views.requests_n", { n: fmtCompact(s.requests ?? 0) })}
                    </span>
                  )
                }
              />
            );
          })}
        </div>
      )}
    </WidgetPanel>
  );
}

interface ProviderStatus {
  provider_id: string;
  slug: string;
  status: string;
  targets?: { uptime_last_30d: number | null; requests_last_30d?: number }[];
}

function ProviderHealth({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ providers?: ProviderStatus[] }>(run, "ai_status.get");
  const providers = (q.data?.providers ?? []).slice(0, limitOf(tile, 10));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/ai/status`} />}>
      <WidgetState q={q} rows={providers.length} empty={t("views.no_providers")}>
        <ul className="divide-y border-t">
          {providers.map((p) => {
            const ts = p.targets ?? [];
            const reqs = sum(ts.map((x) => x.requests_last_30d ?? 0));
            // the targets' uptime weighted by their traffic
            const up = reqs
              ? sum(ts.map((x) => (x.uptime_last_30d ?? 100) * (x.requests_last_30d ?? 0))) / reqs
              : null;
            return (
              <li key={p.provider_id} className="flex min-w-0 items-center gap-3 px-4 py-2.5">
                <span className="min-w-0 flex-1 truncate font-mono text-mono">{p.slug}</span>
                <StatusBadge status={p.status} />
                <span
                  className="w-20 text-end text-meta tabular-nums"
                  title={t("views.uptime_30d")}
                >
                  {up == null ? "–" : fmtRatio(up / 100)}
                </span>
                <span className="w-16 text-end text-meta text-muted-foreground tabular-nums">
                  {fmtCompact(reqs)}
                </span>
              </li>
            );
          })}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

// ---- releases, feedback, experiments, flags ----

interface HealthRow {
  release: string;
  adoption: number;
  crash_free_users: number | null;
  crash_free_sessions: number | null;
}

function ReleasesHealth({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ releases?: HealthRow[] }>(run, "release_health.get");
  const rows = (q.data?.releases ?? []).slice(0, limitOf(tile, 10));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/releases`} />}>
      <WidgetState q={q} rows={rows.length} empty={t("views.no_releases")}>
        <table className="w-full border-t text-body">
          <thead className="text-meta text-muted-foreground">
            <tr className="h-9">
              <th className="px-4 text-start font-medium">{t("views.col.release")}</th>
              <th className="px-4 text-end font-medium">{t("views.col.adoption")}</th>
              <th className="px-4 text-end font-medium">{t("views.kpi.crash_free_users")}</th>
              <th className="hidden px-4 text-end font-medium sm:table-cell">
                {t("views.kpi.crash_free_sessions")}
              </th>
            </tr>
          </thead>
          <tbody className="divide-y">
            {rows.map((r) => (
              <tr key={r.release} className="h-9">
                <td className="max-w-0 truncate px-4">
                  <Link
                    to={`${base}/releases/${encodeURIComponent(r.release)}` as "/"}
                    className="font-mono text-mono hover:underline"
                    title={r.release}
                  >
                    {r.release}
                  </Link>
                </td>
                <td className="px-4 text-end tabular-nums">{fmtRatio(r.adoption)}</td>
                <td className="px-4 text-end tabular-nums">{fmtRatio(r.crash_free_users)}</td>
                <td className="hidden px-4 text-end tabular-nums sm:table-cell">
                  {fmtRatio(r.crash_free_sessions)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </WidgetState>
    </WidgetPanel>
  );
}

interface FeedbackRow {
  id: string;
  message: string | null;
  kind?: string;
  status?: string;
  inserted_at?: string;
  sentiment?: { value: string; label: string } | null;
  ai?: { sentiment_value: string | null; summary: string | null } | null;
}

function FeedbackSentiment({ title, menu, run }: Props) {
  const q = useGroup<{ feedback?: FeedbackRow[] }>(run, "feedback.list", (i) => i.since != null);
  const counts = new Map<string, number>();
  for (const f of q.data?.feedback ?? []) {
    const s = f.sentiment?.label ?? f.ai?.sentiment_value ?? t("views.none");
    counts.set(s, (counts.get(s) ?? 0) + 1);
  }
  const rows = [...counts.entries()]
    .sort((a, b) => b[1] - a[1])
    .map(([label, value]) => ({ label, value }));
  return (
    <WidgetPanel title={title} menu={menu}>
      <Bars q={q} label={title} empty={t("views.no_feedback")} rows={rows} format={fmtNumber} />
    </WidgetPanel>
  );
}

function FeedbackRecent({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ feedback?: FeedbackRow[] }>(run, "feedback.list", (i) => i.since == null);
  const rows = (q.data?.feedback ?? []).slice(0, limitOf(tile, 5));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/feedback`} />}>
      <WidgetState q={q} rows={rows.length} empty={t("views.no_feedback")}>
        <ul className="divide-y border-t">
          {rows.map((f) => (
            <li key={f.id}>
              <Link
                to={`${base}/feedback/${f.id}` as "/"}
                className="flex min-w-0 items-center gap-3 px-4 py-2.5 outline-none hover:bg-muted focus-visible:bg-muted"
              >
                <span className="min-w-0 flex-1 truncate" title={f.message ?? undefined}>
                  {f.ai?.summary || f.message || f.kind}
                </span>
                {f.inserted_at && (
                  <time
                    dateTime={f.inserted_at}
                    title={formatDateTime(f.inserted_at)}
                    className="shrink-0 text-meta text-muted-foreground"
                  >
                    {formatAgo(f.inserted_at)}
                  </time>
                )}
              </Link>
            </li>
          ))}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

interface ExperimentRow {
  id: string;
  key: string;
  name: string;
  started_at: string | null;
}

function ExperimentsRunning({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ experiments?: ExperimentRow[] }>(
    run,
    "experiments.list",
    (i) => i.status === "running" && i.limit !== 100,
  );
  const rows = (q.data?.experiments ?? []).slice(0, limitOf(tile, 5));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/experiments`} />}>
      <WidgetState q={q} rows={rows.length} empty={t("views.no_experiments")} skeleton={3}>
        <ul className="divide-y border-t">
          {rows.map((e) => (
            <li key={e.id}>
              <Link
                to={`${base}/experiments/${e.id}` as "/"}
                className="flex min-w-0 items-center gap-3 px-4 py-2 outline-none hover:bg-muted focus-visible:bg-muted"
              >
                <span className="min-w-0 flex-1 truncate font-medium">{e.name}</span>
                {e.started_at && (
                  <time
                    dateTime={e.started_at}
                    title={formatDateTime(e.started_at)}
                    className="shrink-0 text-meta text-muted-foreground"
                  >
                    {formatAgo(e.started_at)}
                  </time>
                )}
              </Link>
            </li>
          ))}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

interface FlagRow {
  key: string;
  name?: string;
  enabled?: boolean;
  updated_at?: string;
}

function FlagsRecent({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ flags?: FlagRow[] }>(run, "flags.list");
  // flags.list sorts by key: the newest changes first here
  const rows = [...(q.data?.flags ?? [])]
    .sort((a, b) => String(b.updated_at ?? "").localeCompare(String(a.updated_at ?? "")))
    .slice(0, limitOf(tile, 5));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/flags`} />}>
      <WidgetState q={q} rows={rows.length} empty={t("views.no_flags")} skeleton={3}>
        <ul className="divide-y border-t">
          {rows.map((f) => (
            <li key={f.key}>
              <Link
                to={`${base}/flags/${encodeURIComponent(f.key)}` as "/"}
                className="flex min-w-0 items-center gap-3 px-4 py-2 outline-none hover:bg-muted focus-visible:bg-muted"
              >
                <span className="min-w-0 flex-1 truncate font-mono text-mono" title={f.name}>
                  {f.key}
                </span>
                {f.updated_at && (
                  <time
                    dateTime={f.updated_at}
                    title={formatDateTime(f.updated_at)}
                    className="shrink-0 text-meta text-muted-foreground"
                  >
                    {formatAgo(f.updated_at)}
                  </time>
                )}
              </Link>
            </li>
          ))}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

interface StaleRow {
  key: string;
  last_change_at: string;
  exposures_30d: number;
}

function FlagsStale({ tile, title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{ flags?: StaleRow[] }>(run, "flags.stale_report");
  const rows = (q.data?.flags ?? []).slice(0, limitOf(tile, 5));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/flags`} />}>
      <WidgetState q={q} rows={rows.length} empty={t("views.no_stale")} skeleton={3}>
        <ul className="divide-y border-t">
          {rows.map((f) => (
            <li key={f.key}>
              <Link
                to={`${base}/flags/${encodeURIComponent(f.key)}` as "/"}
                className="flex min-w-0 items-center gap-3 px-4 py-2 outline-none hover:bg-muted focus-visible:bg-muted"
              >
                <span className="min-w-0 flex-1 truncate font-mono text-mono">{f.key}</span>
                <time
                  dateTime={f.last_change_at}
                  title={formatDateTime(f.last_change_at)}
                  className="shrink-0 text-meta text-muted-foreground"
                >
                  {formatAgo(f.last_change_at)}
                </time>
              </Link>
            </li>
          ))}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

// ---- revenue ----

const MOVES = ["new", "expansion", "reactivation", "contraction", "churned"] as const;

function RevenueMovements({ title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<{
    series?: { breakdown: string | null; data: Record<string, number | string | null>[] }[];
  }>(run, "revenue.query");
  const pts = q.data?.series?.find((s) => s.breakdown == null)?.data ?? [];
  const totals = MOVES.map((m) => ({
    m,
    v: sum(pts.map((p) => (typeof p[m] === "number" ? Math.abs(p[m] as number) : 0))),
  }));
  const any = totals.some((x) => x.v > 0);
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/revenue/explore`} />}>
      <Bars
        q={q}
        label={title}
        empty={t("insights.no_data")}
        format={(n) => fmtMicrosCompact(n)}
        rows={
          any
            ? totals.map((x) => ({
                label: t(`views.move.${x.m}` as MessageKey),
                // contraction and churn take MRR away
                value: x.m === "contraction" || x.m === "churned" ? -x.v : x.v,
              }))
            : []
        }
      />
    </WidgetPanel>
  );
}

// ---- ad spend ----

/** Spend per group (22 §10.3) with each group's ROAS, from the env's default goals. */
function AdSpendRoas({ title, menu, run }: Props) {
  const base = useBase();
  const q = useGroup<SpendReport>(run, "ad_spend.report");
  const r = q.data;
  const rows: BarRow[] = (r?.rows ?? []).map((x) => ({
    label: r?.group_by === "platform" ? platformName(x.label) : x.label,
    value: x.spend,
    note: x.roas == null ? undefined : roas(x.roas),
  }));
  return (
    <WidgetPanel title={title} menu={menu} actions={<ViewAll to={`${base}/attribution/spend`} />}>
      <Bars
        q={q}
        label={title}
        empty={t("insights.no_data")}
        format={(n) => money(n, r?.currency ?? "USD")}
        rows={rows}
      />
    </WidgetPanel>
  );
}

// ---- numbers other tools keep (12 §8, §10.1) ----

interface Imported {
  series: {
    metric: string;
    labels: Record<string, string>;
    value: number;
    points: [number, number][];
  }[];
  names?: Record<string, Record<string, string>>;
}
const IMPORTED = "imported_metrics.query";
const ms = (n: number) => t("web.ms", { n: fmtCompact(Math.round(n)) });

const CAP_KPIS: {
  metric: string;
  label: MessageKey;
  format?: (n: number) => string;
  higherIsBetter?: boolean;
}[] = [
  { metric: "cap.challenges", label: "views.cap.challenges" },
  { metric: "cap.solve_rate", label: "views.cap.solve_rate", format: fmtRatio },
  {
    metric: "cap.failed_ratio",
    label: "views.cap.failed_ratio",
    format: fmtRatio,
    higherIsBetter: false,
  },
  { metric: "cap.avg_latency", label: "views.cap.solve_time", format: ms, higherIsBetter: false },
];

/** Cap challenges of the range against the previous one. */
function CapOverview({ title, menu, run }: Props) {
  const now = useGroup<Imported>(run, IMPORTED, (i) => i.interval != null);
  const before = useGroup<Imported>(run, IMPORTED, (i) => i.interval == null);
  const of = (d: Imported | undefined, metric: string) =>
    d?.series.find((s) => s.metric === metric);
  return (
    <WidgetPanel title={title} menu={menu}>
      {now.isError ? (
        <QueryError error={now.error} retry={() => now.refetch()} className="m-3" />
      ) : now.data?.series.length === 0 ? (
        <div className="flex flex-1 items-center justify-center">
          <EmptyState variant="no-results" title={t("insights.no_data")} />
        </div>
      ) : (
        <div className="grid grid-cols-2 gap-3 px-4 pb-4 md:grid-cols-4">
          {CAP_KPIS.map(({ metric, label, ...kpi }) => {
            const s = of(now.data, metric);
            return (
              <KpiCard
                key={metric}
                label={t(label)}
                value={s?.value}
                previous={before.data ? (of(before.data, metric)?.value ?? null) : undefined}
                series={s?.points.map((p) => p[1])}
                exact={kpi.format}
                loading={now.isPending}
                {...kpi}
              />
            );
          })}
        </div>
      )}
    </WidgetPanel>
  );
}

function CapCountries({ title, menu, run }: Props) {
  const q = useGroup<Imported>(run, IMPORTED);
  return (
    <WidgetPanel title={title} menu={menu}>
      <Bars
        q={q}
        label={title}
        empty={t("insights.no_data")}
        rows={(q.data?.series ?? []).map((s) => ({
          label: countryLabel(s.labels.country).name,
          value: s.value,
        }))}
      />
    </WidgetPanel>
  );
}

/** Uptime Kuma monitors of a status page: the share of checks that were up, and the average response time. */
function UptimeMonitors({ tile, title, menu, run }: Props) {
  const q = useGroup<Imported>(run, IMPORTED);
  const series = q.data?.series ?? [];
  // the worst first: what is down matters more than what is up
  const rows = series
    .filter((s) => s.metric === "uptime.up")
    .sort((a, b) => a.value - b.value)
    .slice(0, limitOf(tile, 10));
  const ping = new Map(
    series.filter((s) => s.metric === "uptime.ping").map((s) => [s.labels.monitor, s]),
  );
  return (
    <WidgetPanel title={title} menu={menu}>
      <WidgetState q={q} rows={rows.length} empty={t("insights.no_data")}>
        <ul className="@container divide-y border-t">
          {rows.map((s) => {
            const id = s.labels.monitor;
            const p = ping.get(id);
            const name = q.data?.names?.monitor?.[id] ?? id;
            return (
              <li key={id} className="flex min-w-0 items-center gap-3 px-4 py-2.5">
                <span className="min-w-0 flex-1 truncate text-body" title={name}>
                  {name}
                </span>
                <span className="hidden w-24 shrink-0 @md:block">
                  {p && p.points.length > 1 && (
                    <Sparkline
                      values={p.points.map((x) => x[1])}
                      label={t("views.uptime.ping_of", { name })}
                      height={20}
                      fluid
                    />
                  )}
                </span>
                <span className="w-16 shrink-0 text-end text-meta text-muted-foreground tabular-nums">
                  {p ? ms(p.value) : "–"}
                </span>
                <span
                  className="w-16 shrink-0 text-end text-meta tabular-nums"
                  title={t("views.uptime.up")}
                >
                  {fmtRatio(s.value)}
                </span>
              </li>
            );
          })}
        </ul>
      </WidgetState>
    </WidgetPanel>
  );
}

// ---- onboarding ----

function Onboarding({ title, menu }: Props) {
  const { org, project, env } = useScope();
  const base = useBase();
  const events = useOpQuery<{ rows?: unknown[] }>(
    "events.volume",
    { env_id: env.id, interval: "total", limit: 1 },
    { enabled: can(project, "events:read") },
  );
  const flags = useOpQuery<{ flags?: unknown[] }>(
    "flags.list",
    { env_id: env.id, limit: 1 },
    { enabled: can(project, "flags:read") },
  );
  const scripts = useOpQuery<{ scripts?: unknown[] }>(
    "scripts.list",
    { project_id: project.id, limit: 1 },
    { enabled: can(project, "scripts:read") },
  );
  const ai = useOpQuery<{ providers?: unknown[] }>(
    "ai_providers.list",
    { org_id: org.id, limit: 1 },
    { enabled: can(project, "ai:read") },
  );
  const steps = [
    {
      key: "events",
      q: events,
      has: (events.data?.rows ?? []).length > 0,
      to: "/settings/ingest",
      perm: "events:read",
    },
    {
      key: "flags",
      q: flags,
      has: (flags.data?.flags ?? []).length > 0,
      to: "/flags",
      perm: "flags:read",
    },
    {
      key: "scripts",
      q: scripts,
      has: (scripts.data?.scripts ?? []).length > 0,
      to: "/scripts",
      perm: "scripts:read",
    },
    {
      key: "ai",
      q: ai,
      has: (ai.data?.providers ?? []).length > 0,
      to: "/ai/providers",
      perm: "ai:read",
    },
  ].filter((s) => can(project, s.perm));
  const loading = steps.some((s) => s.q.isPending);
  const done = steps.filter((s) => s.has).length;
  return (
    <WidgetPanel
      title={title}
      menu={menu}
      actions={
        !loading && (
          <span className="text-meta text-muted-foreground tabular-nums">
            {t("views.steps_done", { n: done, total: steps.length })}
          </span>
        )
      }
    >
      {loading ? (
        <div className="px-4 pb-4">
          <ListSkeleton rows={steps.length || 3} />
        </div>
      ) : (
        <ul className="grid gap-px border-t bg-border sm:grid-cols-2 lg:grid-cols-4">
          {steps.map((s) => (
            <li key={s.key} className="flex min-w-0 items-center gap-2 bg-card px-4 py-3">
              {s.has ? (
                <CheckCircle2 aria-hidden className="size-4 shrink-0 text-success" />
              ) : (
                <Circle aria-hidden className="size-4 shrink-0 text-muted-foreground" />
              )}
              <span
                className={
                  s.has
                    ? "min-w-0 flex-1 truncate text-muted-foreground line-through"
                    : "min-w-0 flex-1 truncate"
                }
              >
                {t(`views.step.${s.key}` as MessageKey)}
              </span>
              {!s.has && (
                <Button size="xs" variant="outline" render={<Link to={`${base}${s.to}` as "/"} />}>
                  {t("views.step_start")}
                </Button>
              )}
            </li>
          ))}
        </ul>
      )}
    </WidgetPanel>
  );
}
