// One broadcast run (22 §6, §27, #421): status with pause/resume and export, the A/B winner banner (or the manual
// pick), the KPI strip, the variant comparison with intervals and probability to be best (now and over time), the
// series, the link table beside the click map, the channel split, holdout lift, suppressions and the recipients.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Download, Pause, Play, Trophy, Users } from "lucide-react";
import { type ReactNode, useState } from "react";
import { BarList } from "@/components/charts/bar-list";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import { fmtMicros, fmtPct } from "@/components/charts/format";
import { TimeSeries } from "@/components/charts/time-series";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { broadcastTabs } from "@/components/marketing/broadcast-composer";
import { MessagePreview, type Rendered } from "@/components/marketing/message-preview";
import { label, useScope } from "@/components/marketing/shared";
import { Facts, Page, PageHeader, Panel, Section } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import { blockOf, type Measures, RUN_TONE, type Run, ratePct, type Stats } from "@/lib/broadcasts";
import { useOpPages } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type Broadcast, deliveryTone, type Topic } from "@/lib/marketing";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

export const Route = createFileRoute(
  "/$org/$project/$env/messaging/broadcasts/$broadcastId/runs/$runId",
)({
  head: () => ({ meta: [{ title: `${t("bc.run")} · Ket` }] }),
  component: RunPage,
});

const epoch = (iso: string) => Math.floor(new Date(iso).getTime() / 1000);
const ci = (c: [number, number] | null | undefined) =>
  c ? `${ratePct(c[0])} – ${ratePct(c[1])}` : null;

/** Revenue amounts in the env's reporting currency (`revenue_settings.get`), as the revenue pages show them. */
function useMoney() {
  const { project, env } = useScope();
  const settings = useOpQuery<{ reporting_currency?: string }>(
    "revenue_settings.get",
    { env_id: env.id },
    { enabled: can(project, "config:read") },
  );
  const currency = settings.data?.reporting_currency ?? "USD";
  return (n: number | null | undefined) => (n == null ? "—" : fmtMicros(n * 1e6, currency));
}

function RunPage() {
  const { org, project, env } = useScope();
  const { broadcastId: id, runId } = Route.useParams();
  const [machine, setMachine] = useState(false);
  const b = useOpQuery<Broadcast>("broadcasts.get", { env_id: env.id, id });
  const runs = useOpQuery<{ runs: Run[] }>("broadcasts.runs", { env_id: env.id, id, run: runId });
  const stats = useOpQuery<Stats>("broadcasts.stats", {
    env_id: env.id,
    id,
    run: runId,
    machine_opens: machine,
  });
  if (!can(project, "messaging:read")) return <NoAccess />;
  const err = b.error ?? runs.error;
  if (err)
    return (
      <QueryError
        error={err}
        retry={() => {
          b.refetch();
          runs.refetch();
        }}
      />
    );
  const run = runs.data?.runs[0];
  if (!b.data || !run) return <PageSkeleton />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const names = Object.fromEntries(
    blockOf(b.data).variants.map((v) => [v.key, v.name || v.key.toUpperCase()]),
  );
  const nameOf = (k: string | null | undefined) => (k ? (names[k] ?? k.toUpperCase()) : "—");

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("mk.broadcasts"), href: `${base}/messaging/broadcasts` },
          { label: b.data.name, href: `${base}/messaging/broadcasts/${b.data.key}` },
          { label: t("bc.tab_runs"), href: `${base}/messaging/broadcasts/${b.data.key}/runs` },
          { label: t("bc.run_n", { n: run.run }) },
        ]}
        title={`${b.data.name} · ${t("bc.run_n", { n: run.run })}`}
        meta={
          <>
            <StatusBadge
              tone={RUN_TONE[run.status] ?? "neutral"}
              label={label("run", run.status)}
            />
            <span className="tabular-nums">{formatDateTime(run.at)}</span>
            {run.phase && <span>{t("bc.phase_now", { phase: label("bcphase", run.phase) })}</span>}
          </>
        }
        actions={<RunActions broadcast={b.data} run={run} machine={machine} />}
        tabs={broadcastTabs(base, b.data.key, b.data.runs)}
      />
      {run.error && (
        <p
          role="alert"
          className="rounded-xl border border-destructive/30 bg-destructive/5 px-4 py-3 text-body"
        >
          {run.error}
        </p>
      )}
      <WinnerBanner broadcast={b.data} run={run} names={names} />
      {stats.isError ? (
        <QueryError error={stats.error} retry={() => stats.refetch()} />
      ) : !stats.data ? (
        <PageSkeleton />
      ) : (
        <Body
          broadcast={b.data}
          run={run}
          stats={stats.data}
          nameOf={nameOf}
          machine={machine}
          setMachine={setMachine}
        />
      )}
    </Page>
  );
}

function RunActions({
  broadcast: b,
  run,
  machine,
}: {
  broadcast: Broadcast;
  run: Run;
  machine: boolean;
}) {
  const { project, env } = useScope();
  const send = can(project, "messaging:send");
  const pause = useSave("broadcasts.pause", undefined, t("bc.paused"));
  const resume = useSave("broadcasts.resume", undefined, t("bc.resumed"));
  const exp = useSave<{ url: string; name: string }>(
    "broadcasts.export_stats",
    (r) => {
      const a = document.createElement("a");
      a.href = r.url;
      a.download = r.name;
      a.click();
    },
    null,
  );
  const ref = { env_id: env.id, id: b.id, run: run.id };
  return (
    <>
      {send && ["scheduled", "sending", "deciding", "waiting_for_winner"].includes(run.status) && (
        <Button variant="outline" disabled={pause.isPending} onClick={() => pause.mutate(ref)}>
          <Pause aria-hidden />
          {t("bc.pause")}
        </Button>
      )}
      {send && run.status === "paused" && (
        <Button variant="outline" disabled={resume.isPending} onClick={() => resume.mutate(ref)}>
          <Play aria-hidden />
          {t("bc.resume")}
        </Button>
      )}
      <Menu>
        <MenuTrigger render={<Button variant="outline" disabled={exp.isPending} />}>
          <Download aria-hidden />
          {t("bc.export")}
        </MenuTrigger>
        <MenuPopup align="end">
          {(["xlsx", "csv"] as const).map((f) => (
            <MenuItem
              key={f}
              onClick={() => exp.mutate({ ...ref, format: f, machine_opens: machine })}
            >
              {t(`bc.export_${f}`)}
            </MenuItem>
          ))}
        </MenuPopup>
      </Menu>
    </>
  );
}

/** The A/B outcome: the winner with its reason, or (deciding / waiting for a pick) the manual pick. */
function WinnerBanner({
  broadcast: b,
  run,
  names,
}: {
  broadcast: Broadcast;
  run: Run;
  names: Record<string, string>;
}) {
  const { project, env } = useScope();
  const [pick, setPick] = useState<string | null>(null);
  const select = useSave("broadcasts.select_winner", () => setPick(null), t("bc.winner_picked"));
  if (run.mode !== "test_then_winner") return null;
  const d = run.decision;
  const probs = d?.variants ?? {};
  const prob = (k: string) => probs[k]?.prob_best;
  if (run.winner)
    return (
      <Panel className="flex flex-wrap items-center gap-x-4 gap-y-2 px-4 py-3">
        <Trophy aria-hidden className="size-4 shrink-0 text-brand" />
        <span className="font-medium text-body">
          {t("bc.winner_is", { name: names[run.winner] ?? run.winner })}
        </span>
        <span className="text-meta text-muted-foreground">
          {[
            run.winner_reason && label("bcwin", run.winner_reason),
            d?.metric &&
              ((t(`bc.metric_${d.metric}` as MessageKey) as string | undefined) ?? d.metric),
            prob(run.winner) != null && t("bc.prob_best_of", { p: ratePct(prob(run.winner)) }),
            (d?.excluded?.length ?? 0) > 0 &&
              t("bc.excluded", { names: (d?.excluded ?? []).map((k) => names[k] ?? k).join(", ") }),
          ]
            .filter(Boolean)
            .join(" · ")}
        </span>
      </Panel>
    );
  if (!["deciding", "waiting_for_winner"].includes(run.status)) return null;
  const canPick = can(project, "messaging:send");
  return (
    <Panel className="flex flex-col gap-3 px-4 py-3">
      <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <span className="font-medium text-body">
          {run.status === "waiting_for_winner" ? t("bc.waiting_pick") : t("bc.deciding")}
        </span>
        <span className="text-meta text-muted-foreground">
          {[
            run.decide_at && t("bc.decides_at", { at: formatDateTime(run.decide_at) }),
            d?.waiting && label("bcwait", d.waiting),
          ]
            .filter(Boolean)
            .join(" · ")}
        </span>
      </div>
      {canPick && (
        <div className="flex flex-wrap gap-2">
          {Object.keys(d?.variants ?? run.counts.variants ?? names).map((k) => (
            <Button key={k} variant="outline" size="sm" onClick={() => setPick(k)}>
              {t("bc.pick", { name: names[k] ?? k.toUpperCase() })}
              {prob(k) != null && (
                <span className="text-muted-foreground tabular-nums">{ratePct(prob(k))}</span>
              )}
            </Button>
          ))}
        </div>
      )}
      <ConfirmDialog
        open={pick !== null}
        onOpenChange={(o) => !o && setPick(null)}
        destructive={false}
        title={t("bc.pick_title", { name: pick ? (names[pick] ?? pick) : "" })}
        description={t("bc.pick_body", { n: formatNumber(run.counts.phases?.remainder ?? 0) })}
        confirmLabel={t("bc.pick_confirm")}
        pending={select.isPending}
        onConfirm={() =>
          pick && select.mutate({ env_id: env.id, id: b.id, run: run.id, variant: pick })
        }
      />
    </Panel>
  );
}

function Body({
  broadcast: b,
  run,
  stats: s,
  nameOf,
  machine,
  setMachine,
}: {
  broadcast: Broadcast;
  run: Run;
  stats: Stats;
  nameOf: (k: string | null | undefined) => string;
  machine: boolean;
  setMachine: (v: boolean) => void;
}) {
  const { project, env } = useScope();
  const money = useMoney();
  const tot = s.totals;
  const goal = s.goal !== null;
  const variants = s.group_by === "variant" && s.groups.length > 1;

  return (
    <div className="flex min-w-0 flex-col gap-8">
      <KpiStrip label={t("bc.kpis")}>
        <KpiCard
          delta={false}
          label={t("bc.recipients")}
          value={s.recipients}
          format={formatNumber}
        />
        <KpiCard
          delta={false}
          label={t("bc.delivered")}
          value={tot.delivered}
          format={formatNumber}
          footer={<Sub>{ratePct(tot.sent ? tot.delivered / tot.sent : null)}</Sub>}
        />
        <KpiCard
          delta={false}
          label={t("bc.open_rate")}
          value={tot.open_rate}
          format={ratePct}
          exact={ratePct}
          footer={<Sub>{ci(tot.open_rate_ci)}</Sub>}
        />
        <KpiCard
          delta={false}
          label={t("bc.click_rate")}
          value={tot.click_rate}
          format={ratePct}
          exact={ratePct}
          footer={<Sub>{ci(tot.click_rate_ci)}</Sub>}
        />
        {goal && (
          <KpiCard
            delta={false}
            label={t("bc.goal_rate")}
            value={tot.goal_rate ?? null}
            format={ratePct}
            exact={ratePct}
            footer={<Sub>{s.goal?.event}</Sub>}
          />
        )}
        {goal && s.goal?.revenue !== "none" && (
          <KpiCard
            delta={false}
            label={t("bc.revenue")}
            value={tot.revenue ?? null}
            format={money}
            exact={money}
            footer={<Sub>{t("bc.per_recipient", { v: money(tot.revenue_per_recipient) })}</Sub>}
          />
        )}
        <KpiCard
          delta={false}
          label={t("bc.unsubscribes")}
          value={tot.unsubscribes ?? 0}
          format={formatNumber}
          higherIsBetter={false}
          footer={<Sub>{ratePct(tot.unsubscribe_rate)}</Sub>}
        />
      </KpiStrip>

      <Section
        title={t("bc.variants")}
        actions={
          // biome-ignore lint/a11y/noLabelWithoutControl: the Switch is the label's control
          <label className="flex items-center gap-2 text-meta text-muted-foreground">
            <Switch checked={machine} onCheckedChange={setMachine} />
            {t("bc.machine_opens")}
          </label>
        }
      >
        <VariantTable stats={s} winner={run.winner} nameOf={nameOf} />
      </Section>

      {variants && (s.prob_series?.length ?? 0) > 0 && (
        <Panel className="p-4">
          <ProbChart stats={s} nameOf={nameOf} timeZone={project.timezone} />
        </Panel>
      )}

      {s.series.length > 0 && (
        <Panel className="p-4">
          <SeriesChart stats={s} timeZone={project.timezone} />
        </Panel>
      )}

      <LinksSection broadcast={b} run={run} stats={s} nameOf={nameOf} envId={env.id} />

      <div className={cn("grid min-w-0 gap-6 lg:grid-cols-2", s.lift && "xl:grid-cols-3")}>
        <ChannelSplit broadcast={b} run={run} machine={machine} />
        <Suppressed stats={s} />
        {s.lift && <Lift stats={s} />}
      </div>

      <Recipients broadcast={b} run={run} nameOf={nameOf} />
    </div>
  );
}

const Sub = ({ children }: { children: ReactNode }) =>
  children ? (
    <span className="truncate text-meta text-muted-foreground tabular-nums">{children}</span>
  ) : null;

function VariantTable({
  stats: s,
  winner,
  nameOf,
}: {
  stats: Stats;
  winner: string | null;
  nameOf: (k: string | null | undefined) => string;
}) {
  const goal = s.goal !== null;
  const rate = (r: number | undefined, c: [number, number] | null | undefined) => (
    <span className="flex flex-col items-end">
      <span>{ratePct(r)}</span>
      {c && <span className="text-micro text-muted-foreground">{ci(c)}</span>}
    </span>
  );
  const cols: Column<Measures>[] = [
    {
      id: "variant",
      header: t("bc.variant"),
      cell: (m) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate font-medium">
            {s.group_by === "variant" ? nameOf(m.key) : label("channel", m.key)}
          </span>
          {winner && m.key === winner && <StatusBadge tone="success" label={t("bc.winner")} />}
        </span>
      ),
    },
    {
      id: "recipients",
      header: t("bc.recipients"),
      numeric: true,
      cell: (m) => formatNumber(m.recipients ?? 0),
    },
    {
      id: "delivered",
      header: t("bc.delivered"),
      numeric: true,
      cell: (m) => formatNumber(m.delivered),
    },
    {
      id: "open",
      header: t("bc.open_rate"),
      numeric: true,
      cell: (m) => rate(m.open_rate, m.open_rate_ci),
    },
    {
      id: "click",
      header: t("bc.click_rate"),
      numeric: true,
      cell: (m) => rate(m.click_rate, m.click_rate_ci),
    },
    ...(goal
      ? [
          {
            id: "goal",
            header: t("bc.goal_rate"),
            numeric: true,
            cell: (m: Measures) => rate(m.goal_rate, m.goal_rate_ci),
          },
        ]
      : []),
    {
      id: "unsub",
      header: t("bc.unsubscribe_rate"),
      numeric: true,
      hideable: true,
      cell: (m) => ratePct(m.unsubscribe_rate),
    },
    {
      id: "bounce",
      header: t("bc.bounce_rate"),
      numeric: true,
      hideable: true,
      defaultHidden: true,
      cell: (m) => ratePct(m.bounce_rate),
    },
    {
      id: "prob",
      header: t("bc.prob_best"),
      numeric: true,
      className: "w-40",
      cell: (m) =>
        m.prob_best == null ? (
          "—"
        ) : (
          <span className="flex items-center justify-end gap-2">
            <span aria-hidden className="h-1.5 w-16 overflow-hidden rounded-full bg-muted">
              <span
                className="block h-full rounded-full bg-chart-1"
                style={{ width: `${m.prob_best * 100}%` }}
              />
            </span>
            {ratePct(m.prob_best)}
          </span>
        ),
    },
  ];
  return (
    <DataGrid
      id="bc-variants"
      lines={2}
      label={t("bc.variants")}
      columns={cols}
      rows={s.groups}
      rowKey={(m) => m.key ?? "all"}
      controls={false}
    />
  );
}

function ProbChart({
  stats: s,
  nameOf,
  timeZone,
}: {
  stats: Stats;
  nameOf: (k: string | null | undefined) => string;
  timeZone: string;
}) {
  const ps = s.prob_series ?? [];
  const keys = s.groups.map((g) => g.key ?? "");
  const cols = {
    xs: ps.map((p) => epoch(p.at)),
    ys: keys.map((k) => ps.map((p) => (p.probs[k] == null ? null : p.probs[k] * 100))),
    labels: keys.map((k) => nameOf(k)),
  };
  const last = ps[ps.length - 1];
  return (
    <ChartFrame
      label={t("bc.prob_over_time")}
      title={t("bc.prob_over_time")}
      timeZone={timeZone}
      summary={keys.map((k) => `${nameOf(k)}: ${ratePct(last?.probs[k])}`).join(", ")}
      table={() => (
        <DataTable
          caption={t("bc.prob_over_time")}
          columns={["", ...keys.map((k) => nameOf(k))]}
          rows={ps.map((p) => [formatDateTime(p.at), ...keys.map((k) => ratePct(p.probs[k]))])}
        />
      )}
    >
      {(describedBy) => (
        <TimeSeries
          cols={cols}
          height={200}
          label={t("bc.prob_over_time")}
          describedBy={describedBy}
          yMin={0}
          yMax={100}
          format={(n) => fmtPct(Math.round(n))}
          timeZone={timeZone}
        />
      )}
    </ChartFrame>
  );
}

function SeriesChart({ stats: s, timeZone }: { stats: Stats; timeZone: string }) {
  const keys = ["delivered", "opens", "clicks"] as const;
  const cols = {
    xs: s.series.map((p) => epoch(p.at)),
    ys: keys.map((k) => s.series.map((p) => p[k])),
    labels: keys.map((k) => t(`bc.${k}`)),
  };
  return (
    <ChartFrame
      label={t("bc.activity")}
      title={t("bc.activity")}
      timeZone={timeZone}
      summary={keys.map((k) => `${t(`bc.${k}`)}: ${formatNumber(s.totals[k])}`).join(", ")}
      table={() => (
        <DataTable
          caption={t("bc.activity")}
          columns={["", ...keys.map((k) => t(`bc.${k}`))]}
          rows={s.series.map((p) => [formatDateTime(p.at), ...keys.map((k) => p[k])])}
        />
      )}
    >
      {(describedBy) => (
        <TimeSeries
          cols={cols}
          height={220}
          label={t("bc.activity")}
          describedBy={describedBy}
          interval={s.series.at(-1)?.interval ?? "hour"}
          timeZone={timeZone}
        />
      )}
    </ChartFrame>
  );
}

/** Clicks per tracked link beside the variant's email with each link's share drawn on it. */
function LinksSection({
  broadcast: b,
  stats: s,
  nameOf,
  envId,
}: {
  broadcast: Broadcast;
  run: Run;
  stats: Stats;
  nameOf: (k: string | null | undefined) => string;
  envId: string;
}) {
  const keys = [...new Set(s.links.map((l) => l.variant))];
  const [variant, setVariant] = useState<string | null>(null);
  const v = variant ?? (s.winner && keys.includes(s.winner) ? s.winner : keys[0]);
  const email = blockOf(b).channels.some((c) => c.channel === "email");
  const preview = useOpQuery<Rendered>(
    "broadcasts.preview",
    { env_id: envId, id: b.id, variant: v, channel: "email" },
    { enabled: !!v && email },
  );
  if (keys.length === 0) return null;
  const links = s.links.filter((l) => l.variant === v);
  return (
    <Section
      title={t("bc.links")}
      actions={
        keys.length > 1 && (
          <Tabs value={v} onValueChange={(k) => setVariant(String(k))}>
            <TabsList variant="segmented" aria-label={t("bc.variants")}>
              {keys.map((k) => (
                <TabsTab key={k} value={k}>
                  {nameOf(k)}
                </TabsTab>
              ))}
            </TabsList>
          </Tabs>
        )
      }
    >
      <div
        className={cn("grid min-w-0 gap-6", email && "lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]")}
      >
        <DataGrid
          id="bc-links"
          label={t("bc.links")}
          controls={false}
          rows={links}
          rowKey={(l) => `${l.variant}-${l.index}`}
          columns={[
            {
              id: "url",
              header: t("bc.link"),
              title: (l) => l.url ?? undefined,
              cell: (l) => (
                <span className="flex min-w-0 items-center gap-2">
                  <span className="text-micro text-muted-foreground tabular-nums">{l.index}</span>
                  <span className="truncate">{l.url ?? "—"}</span>
                </span>
              ),
            },
            {
              id: "unique",
              header: t("bc.unique_clicks"),
              numeric: true,
              cell: (l) => formatNumber(l.unique_clicks),
            },
            { id: "share", header: t("bc.share"), numeric: true, cell: (l) => ratePct(l.share) },
          ]}
        />
        {email && (
          <Panel className="overflow-hidden">
            {preview.data ? (
              <MessagePreview preview={preview.data} view="desktop" clicks={links} />
            ) : preview.isError ? (
              <QueryError error={preview.error} retry={() => preview.refetch()} />
            ) : (
              <div className="h-80" />
            )}
          </Panel>
        )}
      </div>
    </Section>
  );
}

function ChannelSplit({
  broadcast: b,
  run,
  machine,
}: {
  broadcast: Broadcast;
  run: Run;
  machine: boolean;
}) {
  const { env } = useScope();
  const q = useOpQuery<Stats>("broadcasts.stats", {
    env_id: env.id,
    id: b.id,
    run: run.id,
    group_by: "channel",
    machine_opens: machine,
    series: false,
  });
  const groups = q.data?.groups ?? [];
  return (
    <Section title={t("bc.channel_split")} bordered>
      <div className="p-4">
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} />
        ) : (
          <BarList
            label={t("bc.channel_split")}
            format={formatNumber}
            rows={groups.map((g) => ({
              label: label("channel", g.key),
              value: g.delivered,
              note: `${ratePct(g.click_rate)} ${t("bc.ctr_short")}`,
            }))}
          />
        )}
      </div>
    </Section>
  );
}

function Lift({ stats: s }: { stats: Stats }) {
  const money = useMoney();
  const l = s.lift;
  if (!l) return null;
  return (
    <Section title={t("bc.lift")} bordered>
      <div className="px-4 py-2">
        <Facts
          items={[
            [
              t("bc.lift"),
              l.lift == null ? "—" : `${l.lift >= 0 ? "+" : "−"}${ratePct(Math.abs(l.lift))}`,
            ],
            [
              t("bc.lift_interval"),
              l.lift_ci ? `${ratePct(l.lift_ci[0])} – ${ratePct(l.lift_ci[1])}` : "—",
            ],
            [t("bc.prob_positive"), ratePct(l.prob_positive)],
            [t("bc.goal_rate_sent"), ratePct(l.sent_goal_rate)],
            [t("bc.goal_rate_holdout"), ratePct(l.holdout_goal_rate)],
            [t("bc.holdout_size"), formatNumber(l.holdout_recipients)],
            [t("bc.incremental_conversions"), formatNumber(Math.round(l.incremental_conversions))],
            ...(s.goal?.revenue !== "none"
              ? [[t("bc.incremental_revenue"), money(l.incremental_revenue)] as [string, string]]
              : []),
          ]}
        />
      </div>
    </Section>
  );
}

function Suppressed({ stats: s }: { stats: Stats }) {
  const { project } = useScope();
  const topics = useOpQuery<{ topics: Topic[] }>("topics.list", {
    project_id: project.id,
    limit: 200,
  });
  const topicName = (key: string | null) =>
    key == null
      ? t("bc.all_topics")
      : (topics.data?.topics.find((x) => x.key === key)?.name ?? key);
  const reasons = Object.entries(s.suppressed).sort((a, b) => b[1] - a[1]);
  return (
    <Section title={t("bc.not_sent")} bordered>
      <div className="flex flex-col gap-4 p-4">
        {reasons.length === 0 && s.unsubscribes_by.length === 0 ? (
          <p className="text-body text-muted-foreground">{t("bc.none_suppressed")}</p>
        ) : (
          <>
            {reasons.length > 0 && (
              <BarList
                label={t("bc.not_sent")}
                format={formatNumber}
                rows={reasons.map(([r, n]) => ({ label: label("reason", r), value: n }))}
              />
            )}
            {s.unsubscribes_by.length > 0 && (
              <div className="flex flex-col gap-1">
                <h3 className="font-medium text-meta text-muted-foreground">
                  {t("bc.unsubscribes")}
                </h3>
                <BarList
                  label={t("bc.unsubscribes")}
                  format={formatNumber}
                  rows={s.unsubscribes_by.map((u) => ({
                    label: `${topicName(u.topic)} · ${label("unsub", u.source)}`,
                    value: u.count,
                  }))}
                />
              </div>
            )}
          </>
        )}
      </div>
    </Section>
  );
}

interface Recipient {
  user_id: string;
  phase: string;
  variant: string | null;
  slot_at: string;
  deliveries: { delivery_id: string; channel: string; status: string; reason: string | null }[];
}

const PHASES = ["all", "test", "remainder", "holdout"] as const;

function Recipients({
  broadcast: b,
  run,
  nameOf,
}: {
  broadcast: Broadcast;
  run: Run;
  nameOf: (k: string | null | undefined) => string;
}) {
  const { org, project, env } = useScope();
  const [phase, setPhase] = useState<(typeof PHASES)[number]>("all");
  const q = useOpPages<{ recipients: Recipient[]; next: string | null }>("broadcasts.recipients", {
    env_id: env.id,
    id: b.id,
    run: run.id,
    ...(phase === "all" ? {} : { phase }),
    limit: 50,
  });
  const phases = PHASES.filter((p) => p === "all" || (run.counts.phases?.[p] ?? 0) > 0);
  const params = { org: org.slug, project: project.slug, env: env.slug };
  const cols: Column<Recipient>[] = [
    {
      id: "user",
      header: t("bc.user"),
      cell: (r) => (
        <Link
          to="/$org/$project/$env/users/$userId"
          params={{ ...params, userId: r.user_id }}
          className="truncate font-mono text-mono underline-offset-2 hover:underline"
        >
          {r.user_id}
        </Link>
      ),
    },
    { id: "phase", header: t("bc.phase"), cell: (r) => label("bcphase", r.phase) },
    { id: "variant", header: t("bc.variant"), cell: (r) => nameOf(r.variant) },
    {
      id: "slot",
      header: t("bc.slot"),
      hideable: true,
      cell: (r) => (
        <span className="whitespace-nowrap tabular-nums">{formatDateTime(r.slot_at)}</span>
      ),
    },
    {
      id: "deliveries",
      header: t("bc.deliveries"),
      cell: (r) =>
        r.deliveries.length === 0 ? (
          <span className="text-muted-foreground">—</span>
        ) : (
          <span className="flex flex-wrap gap-1">
            {r.deliveries.map((d) => (
              <StatusBadge
                key={d.delivery_id}
                tone={deliveryTone(d.status)}
                label={`${label("channel", d.channel)} · ${label("dl", d.status)}`}
              />
            ))}
          </span>
        ),
    },
  ];
  return (
    <Section title={t("bc.recipients")}>
      <DataGrid
        id="bc-recipients"
        label={t("bc.recipients")}
        columns={cols}
        rows={q.data?.pages.flatMap((p) => p.recipients)}
        rowKey={(r) => r.user_id}
        loading={q.isPending}
        paging={q}
        toolbar={
          phases.length > 2 && (
            <Tabs value={phase} onValueChange={(p) => setPhase(p as (typeof PHASES)[number])}>
              <TabsList variant="segmented" aria-label={t("bc.phase")}>
                {phases.map((p) => (
                  <TabsTab key={p} value={p}>
                    {label("bcphase", p)}
                  </TabsTab>
                ))}
              </TabsList>
            </Tabs>
          )
        }
        empty={<EmptyState icon={<Users aria-hidden />} title={t("bc.no_recipients")} />}
      />
    </Section>
  );
}
