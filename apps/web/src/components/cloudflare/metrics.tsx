// Cloudflare → Metrics (28 §15, #588): what Ket reads through the API and how much of Cloudflare's limit that takes,
// the Workers it reads metrics of (each a monitor), their crons, and this month's Workers usage with its cost.
import { Link } from "@tanstack/react-router";
import { History, Trash2 } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Ago, Loaded, Section, SettingsForm, useSave } from "@/components/settings/kit";
import { EmptyState } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Progress, ProgressIndicator, ProgressTrack } from "@/components/ui/progress";
import { fmtBytes } from "@/lib/ai-obs";
import { useOpQuery } from "@/lib/api";
import { type Streams, type Tracked, workerKey } from "@/lib/cloudflare";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { usd } from "@/lib/railway";
import type { Out } from "@/lib/scripts";
import type { CfContext } from "./page";
import { Middle } from "./parts";

type Usage = Out<"cloudflare_usage.get">;
type Cron = NonNullable<Out<"cloudflare_crons.list">["crons"]>[number];

export function CloudflareMetrics({ c }: { c: CfContext }) {
  const id = c.install?.id ?? "";
  const q = useOpQuery<Streams>(
    "cloudflare_metrics.streams",
    { org_id: c.org.id, id },
    { refetchInterval: 60_000 },
  );
  const crons = useCrons(c);
  return (
    <>
      <UsageCost c={c} />
      {/* all of it at once: the crons sit between the other two */}
      <Loaded q={crons.isPending ? ({ ...q, isPending: true } as typeof q) : q}>
        {(s) => (
          <>
            <Workers c={c} s={s} />
            <Crons c={c} />
            <Reading c={c} s={s} />
          </>
        )}
      </Loaded>
    </>
  );
}

function UsageCost({ c }: { c: CfContext }) {
  const q = useOpQuery<Usage>("cloudflare_usage.get", { ...c.scope, id: c.install?.id });
  const rows = q.data?.accounts ?? [];
  const sum = (f: (a: (typeof rows)[number]) => number | undefined) =>
    rows.length ? rows.reduce((n, a) => n + (f(a) ?? 0), 0) : null;
  const tile = { delta: false, loading: q.isPending, error: q.isError } as const;
  return (
    <Section
      title={rows[0]?.month ? t("cf.usage_of", { month: rows[0].month }) : t("cf.usage")}
      variant="bare"
    >
      <KpiStrip label={t("cf.usage")} className="grid-cols-2 lg:grid-cols-4">
        <KpiCard {...tile} label={t("cf.requests")} value={sum((a) => a.requests)} />
        <KpiCard
          {...tile}
          label={t("cf.cpu_time")}
          value={sum((a) => a.cpu_ms)}
          format={(n) => cpu(n)}
          exact={(n) => `${formatNumber(n)} ms`}
        />
        <KpiCard
          {...tile}
          label={t("cf.observability_data")}
          value={sum((a) => a.observability_bytes)}
          format={fmtBytes}
          exact={(n) => `${formatNumber(n)} B`}
        />
        <KpiCard
          {...tile}
          label={t("cf.estimate")}
          value={sum((a) => a.estimate?.total)}
          format={usd}
          exact={usd}
          footer={
            q.data?.pricing?.read_on ? t("cf.prices_of", { at: q.data.pricing.read_on }) : undefined
          }
        />
      </KpiStrip>
    </Section>
  );
}

const cpu = (ms: number) =>
  ms < 60_000
    ? `${formatNumber(Math.round(ms / 100) / 10)} s`
    : ms < 3_600_000
      ? `${formatNumber(Math.round(ms / 6000) / 10)} min`
      : `${formatNumber(Math.round(ms / 360_000) / 10)} h`;

function Workers({ c, s }: { c: CfContext; s: Streams }) {
  const [backfill, setBackfill] = useState<Tracked | null>(null);
  const untrack = useSave("cloudflare_workers.untrack", undefined, t("cf.untracked"));
  const fill = useSave("cloudflare_metrics.backfill", () => setBackfill(null), t("cf.backfilling"));
  const scope = { org_id: c.org.id, id: c.install?.id };
  const pct = (n: number | null | undefined) =>
    n == null ? "—" : `${formatNumber(Math.round(n * 1000) / 10)}%`;
  const columns: Column<Tracked>[] = [
    {
      id: "script",
      header: t("cf.worker"),
      className: "min-w-44",
      title: (w) => w.script,
      cell: (w) =>
        w.monitor_id ? (
          <Link
            to={`${c.base}/nodes/${w.monitor_id}` as "/"}
            aria-label={w.script}
            className="block rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          >
            <Middle>{w.script ?? ""}</Middle>
          </Link>
        ) : (
          <Middle>{w.script ?? ""}</Middle>
        ),
    },
    {
      id: "state",
      header: t("cf.status"),
      cell: (w) =>
        w.present === false ? (
          <StatusBadge tone="neutral" label={t("cf.state_gone")} />
        ) : (
          <StatusBadge status={w.state} />
        ),
    },
    {
      id: "errors",
      header: t("cf.error_ratio"),
      numeric: true,
      title: (w) => t("cf.error_limit", { limit: pct(w.error_ratio_limit) }),
      cell: (w) => (
        <span
          className={
            (w.error_ratio ?? 0) > (w.error_ratio_limit ?? 1)
              ? "text-destructive-foreground"
              : undefined
          }
        >
          {pct(w.error_ratio)}
        </span>
      ),
    },
    { id: "seen", header: t("cf.last_request"), cell: (w) => <Ago at={w.last_seen_at} /> },
    {
      id: "history",
      header: t("cf.history"),
      className: "max-lg:hidden",
      cell: (w) => {
        const p = w.backfill?.progress ?? 1;
        return p >= 1 ? (
          t("cf.days_n", { n: formatNumber(w.backfill?.days ?? 0) })
        ) : (
          <span className="tabular-nums">{`${Math.round(p * 100)}%`}</span>
        );
      },
    },
  ];
  return (
    <Section title={t("cf.tracked_workers")} variant="bare">
      <DataGrid
        id="cloudflare-tracked"
        label={t("cf.tracked_workers")}
        columns={columns}
        rows={s.workers ?? []}
        rowKey={workerKey}
        controls={false}
        rowActions={(w) => [
          c.monitors && {
            id: "backfill",
            label: t("cf.backfill"),
            icon: <History aria-hidden />,
            onSelect: () => setBackfill(w),
          },
          copyAction("name", t("cf.copy_name"), w.script ?? ""),
          c.monitors && {
            id: "untrack",
            label: t("cf.untrack"),
            icon: <Trash2 aria-hidden />,
            destructive: true,
            confirm: {
              title: t("cf.untrack_title", { worker: w.script ?? "" }),
              description: t("cf.untrack_body"),
            },
            onSelect: () =>
              untrack.mutateAsync({ ...scope, script: w.script, account_id: w.account_id }),
          },
        ]}
        empty={
          <EmptyState
            title={t("cf.none_tracked")}
            level={2}
            action={
              c.monitors && (
                <Button onClick={() => c.connect({ step: "metrics" })}>
                  {t("cf.track_workers")}
                </Button>
              )
            }
          />
        }
      />
      <Dialog open={!!backfill} onOpenChange={(o) => !o && setBackfill(null)}>
        <DialogPopup size="sm">
          <DialogHeader>
            <DialogTitle>{t("cf.backfill_of", { worker: backfill?.script ?? "" })}</DialogTitle>
          </DialogHeader>
          <SettingsForm
            dialog
            fields={[
              {
                name: "days",
                label: t("cf.backfill_days"),
                kind: "number",
                min: 1,
                max: 31,
                step: 1,
                required: true,
                help: t("cf.backfill_hint"),
              },
            ]}
            value={{}}
            pending={fill.isPending}
            saveLabel={t("cf.backfill_start")}
            onSave={(v) =>
              fill.mutate({
                ...scope,
                days: Number(v.days),
                script: backfill?.script,
                account_id: backfill?.account_id,
              })
            }
          />
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

const CRON_TONE: Record<string, Tone> = { ok: "success", missed: "error", waiting: "neutral" };

const useCrons = (c: CfContext) =>
  useOpQuery<Out<"cloudflare_crons.list">>("cloudflare_crons.list", {
    env_id: c.env.id,
    limit: 200,
  });

function Crons({ c }: { c: CfContext }) {
  const q = useCrons(c);
  const rows = q.data?.crons ?? [];
  if (rows.length === 0) return null;
  return (
    <Section title={t("cf.crons")} variant="bare">
      <DataGrid<Cron>
        id="cloudflare-crons"
        label={t("cf.crons")}
        controls={false}
        columns={[
          {
            id: "worker",
            header: t("cf.worker"),
            className: "min-w-44",
            title: (r) => r.script,
            cell: (r) => <Middle>{r.script ?? ""}</Middle>,
          },
          {
            id: "cron",
            header: t("cf.schedule"),
            cell: (r) => <span className="font-mono text-mono">{r.cron}</span>,
          },
          {
            id: "status",
            header: t("cf.status"),
            title: (r) => r.missed?.map(formatDateTime).join(", "),
            cell: (r) => (
              <StatusBadge
                tone={CRON_TONE[r.status ?? ""] ?? "neutral"}
                label={t(`cf.cron_${r.status ?? "waiting"}` as MessageKey)}
              />
            ),
          },
          { id: "last", header: t("cf.last_run"), cell: (r) => <Ago at={r.last_run_at} /> },
        ]}
        rows={rows}
        rowKey={(r) => `${r.account_id}/${r.script}/${r.cron}`}
      />
    </Section>
  );
}

function Reading({ c, s }: { c: CfContext; s: Streams }) {
  const b = s.budget ?? {};
  const cap = (b.limit ?? 0) * (b.share ?? 0);
  const save = useSave("integrations.update");
  const cfg = (c.install?.config ?? {}) as Record<string, unknown>;
  const notes = [s.queues_error, s.backfill_error].filter((x): x is string => !!x);
  return (
    <>
      <Section
        title={t("cf.budget")}
        actions={s.throttled && <StatusBadge tone="warning" label={t("cf.throttled")} />}
      >
        <Progress value={Math.min(b.planned ?? 0, cap)} max={cap || 1} aria-label={t("cf.budget")}>
          <span className="text-body">
            {t("cf.budget_used", {
              planned: formatNumber(Math.round((b.planned ?? 0) * 10) / 10),
              cap: formatNumber(Math.round(cap)),
            })}
          </span>
          <ProgressTrack>
            <ProgressIndicator />
          </ProgressTrack>
        </Progress>
        {s.paused_until && (
          <p className="mt-2 text-meta text-muted-foreground">
            {t("cf.paused_until", { at: formatDateTime(s.paused_until) })}
          </p>
        )}
      </Section>
      <Section title={t("cf.settings")} variant="flush">
        <SettingsForm
          key={JSON.stringify(cfg)}
          disabled={!c.edit}
          fields={[
            {
              name: "budget_share",
              label: t("cf.budget_share"),
              kind: "number",
              min: 0.05,
              max: 0.9,
              step: "any",
              placeholder: "0.3",
              help: t("cf.budget_share_hint"),
            },
            {
              name: "metrics_every_s",
              label: t("cf.metrics_every"),
              kind: "number",
              min: 300,
              max: 3600,
              placeholder: "300",
              help: t("cf.seconds"),
            },
          ]}
          value={cfg}
          pending={save.isPending}
          onSave={(config) => save.mutate({ ...ownScope(c), id: c.install?.id, config })}
        />
      </Section>
      <Section title={t("cf.streams")} variant="bare">
        <div className="flex flex-col gap-3">
          {notes.map((n) => (
            <Alert key={n} variant="warning">
              <AlertTitle>{n}</AlertTitle>
            </Alert>
          ))}
          <DataGrid
            id="cloudflare-streams"
            label={t("cf.streams")}
            controls={false}
            columns={[
              {
                id: "name",
                header: t("cf.what"),
                title: (r) => r.error ?? undefined,
                cell: (r) => t(`cf.stream_${r.name}` as MessageKey),
              },
              {
                id: "every",
                header: t("cf.every"),
                numeric: true,
                cell: (r) => every((r.every_s ?? 0) * (r.stretch ?? 1)),
              },
              {
                id: "queries",
                header: t("cf.queries"),
                numeric: true,
                className: "max-lg:hidden",
                cell: (r) => formatNumber(r.queries ?? 0),
              },
              { id: "last", header: t("cf.last_run"), cell: (r) => <Ago at={r.last_run_at} /> },
              {
                id: "error",
                header: t("cf.status"),
                title: (r) => r.error ?? undefined,
                cell: (r) =>
                  r.error ? (
                    <span className="text-destructive-foreground">{r.error}</span>
                  ) : (
                    <StatusBadge
                      tone={r.last_run_at ? "success" : "neutral"}
                      label={t(r.last_run_at ? "cf.delivery_ok" : "cf.cron_waiting")}
                    />
                  ),
              },
            ]}
            rows={s.streams ?? []}
            rowKey={(r) => r.name ?? ""}
          />
        </div>
      </Section>
    </>
  );
}

const every = (s: number) =>
  s < 3600
    ? t("cf.minutes_n", { n: Math.round(s / 60) })
    : t("cf.hours_n", { n: Math.round(s / 360) / 10 });

/** Where the connection lives: an update names its own level. */
export function ownScope(c: CfContext) {
  const i = c.install;
  return i?.scope === "environment"
    ? c.scope
    : i?.scope === "project"
      ? { org_id: c.org.id, project_id: c.project.id }
      : { org_id: c.org.id };
}
