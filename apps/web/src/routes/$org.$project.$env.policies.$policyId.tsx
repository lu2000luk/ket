// One behavior policy (08 §2.5 `/policies/$policyId`, 05 §8.6): lifecycle actions in the header (start, pause,
// resume, halt, fit and check now), the halt banner, the arm shares, the evaluation (readout and per-metric
// tables of the policy's experiment), what it chooses between (candidates, targets) and how (preset, shares, delta
// source), the fitted models with the "possibly biased (observational)" badge, and the current model's delta
// heatmap (behavior dims × candidate variants).
import { createFileRoute, Link } from "@tanstack/react-router";
import { OctagonX } from "lucide-react";
import { useState } from "react";
import { Confirm } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { MetricTable, VerdictCard } from "@/components/experiments/results";
import { Choice } from "@/components/flags/choice";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { PolicyStatusBadge } from "@/components/policies/status";
import { EmptyState, ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Metric } from "@/lib/experiments";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  deltaScale,
  type Policy,
  type PolicyModel,
  type PolicyResults,
  PRESETS,
  type Preset,
  sharesLabel,
} from "@/lib/policies";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/policies/$policyId")({
  component: PolicyPage,
});

type Action = "start" | "pause" | "resume" | "fit" | "check";

function PolicyPage() {
  const { org, project, env } = Route.useRouteContext();
  const { policyId } = Route.useParams();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const ref = { env_id: env.id, id: policyId };
  const canWrite = can(project, "experiments:write");
  const q = useOpQuery<Policy>("policies.get", ref);
  const [halting, setHalting] = useState(false);
  const done = (msg: MessageKey) => ({
    onSuccess: () => toast.success(t(msg)),
    onError: (e: Error) => toast.error(e),
  });
  const mutations = {
    start: useOpMutation("policies.start", done("pol.started")),
    pause: useOpMutation("policies.pause", done("pol.paused")),
    resume: useOpMutation("policies.resume", done("pol.resumed")),
    fit: useOpMutation("policies.fit", done("pol.fitted")),
    check: useOpMutation("policies.check", done("pol.checked")),
  };
  const halt = useOpMutation("policies.halt", {
    onSuccess: () => {
      setHalting(false);
      toast.success(t("pol.halted_done"));
    },
    onError: (e) => toast.error(e),
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const p = q.data;
  const run = (a: Action, variant: "default" | "outline" | "ghost" = "outline") => (
    <Button
      key={a}
      variant={variant}
      loading={mutations[a].isPending}
      onClick={() => mutations[a].mutate(ref)}
    >
      {t(`pol.action_${a}` as MessageKey)}
    </Button>
  );
  const live = p?.status === "learning" || p?.status === "active";
  const actions =
    p && canWrite ? (
      <>
        {live && run("check", "ghost")}
        {run("fit", p.status === "draft" ? "outline" : "ghost")}
        {live && (
          <Button variant="outline" onClick={() => setHalting(true)}>
            <OctagonX aria-hidden />
            {t("pol.action_halt")}
          </Button>
        )}
        {live && run("pause")}
        {p.status === "draft" && run("start", "default")}
        {(p.status === "paused" || p.status === "halted") && run("resume", "default")}
      </>
    ) : undefined;

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("pol.title"), href: `${base}/policies` },
          { label: p?.name ?? policyId },
        ]}
        title={p ? p.name : <Skeleton className="h-7 w-64" />}
        meta={
          p && (
            <>
              <PolicyStatusBadge status={p.status} />
              <code className="text-mono text-foreground">{p.key}</code>
              {p.definition.candidates.map((c) => (
                <Link
                  key={c.flag}
                  to={`${base}/flags/${encodeURIComponent(c.flag)}` as "/"}
                  className="text-mono hover:text-foreground hover:underline"
                >
                  {c.flag}
                </Link>
              ))}
              {p.current_model != null && (
                <span className="tabular-nums">{t("pol.model_v", { v: p.current_model })}</span>
              )}
              {p.definition.delta_source === "observational" && (
                <StatusBadge tone="warning" label={t("pol.biased")} />
              )}
            </>
          )
        }
        actions={actions}
      />
      {p ? <Body policy={p} canWrite={canWrite} /> : <ListSkeleton rows={6} />}
      {p && (
        <Confirm
          open={halting}
          onOpenChange={setHalting}
          title={t("pol.halt_title", { name: p.name })}
          description={t("pol.halt_body")}
          action={t("pol.action_halt")}
          loading={halt.isPending}
          onConfirm={() => halt.mutate(ref)}
        />
      )}
    </Page>
  );
}

function Body({ policy: p, canWrite }: { policy: Policy; canWrite: boolean }) {
  const { project, env } = Route.useRouteContext();
  const ref = { env_id: env.id, id: p.key };
  const results = useOpQuery<PolicyResults>("policies.results", ref, {
    enabled: p.status !== "draft",
  });
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const metricName = (id: string, key: string) =>
    metrics.data?.metrics.find((m) => m.id === id)?.name ?? key;
  const r = results.data;
  const body = r?.result?.result;
  const h = p.halt_reason;

  return (
    <div className="flex min-w-0 flex-col gap-8">
      {p.status === "halted" && h && (
        <Alert variant="error">
          <OctagonX aria-hidden />
          <AlertTitle>{t(`pol.halt_${h.reason}` as MessageKey, { reason: h.reason })}</AlertTitle>
          <AlertDescription>
            {[h.note, h.at && formatDateTime(h.at)].filter(Boolean).join(" · ") ||
              t("pol.halt_resume_hint")}
          </AlertDescription>
        </Alert>
      )}

      {p.status === "draft" ? (
        <Panel>
          <EmptyState title={t("pol.draft_title")} description={t("pol.draft_body")} />
        </Panel>
      ) : results.isError ? (
        <QueryError error={results.error} retry={() => results.refetch()} className="" />
      ) : !r ? (
        <ListSkeleton rows={4} />
      ) : (
        <>
          <KpiStrip label={t("pol.arms")}>
            {r.arms.map((a) => (
              <KpiCard
                key={a.arm}
                compare={false}
                label={t(`pol.arm_${a.arm}` as MessageKey, { arm: a.arm })}
                value={a.share}
                format={(n) => `${(n * 100).toFixed(1)}%`}
                exact={(n) => `${(n * 100).toFixed(3)}%`}
                footer={
                  a.arm === r.control ? (
                    <span className="text-muted-foreground">{t("pol.arm_control")}</span>
                  ) : undefined
                }
              />
            ))}
          </KpiStrip>
          {r.readout && <VerdictCard readout={r.readout} />}
          {body ? (
            <Section title={t("pol.evaluation")} description={t("pol.evaluation_help")}>
              <div className="flex flex-col gap-4">
                {body.metrics.map((m) => (
                  <MetricTable
                    key={`${m.role}:${m.key}`}
                    metric={m}
                    name={metricName(m.metric, m.key)}
                    control={body.control}
                  />
                ))}
              </div>
            </Section>
          ) : (
            <Panel>
              <EmptyState title={t("pol.no_analysis")} description={t("pol.no_analysis_body")} />
            </Panel>
          )}
        </>
      )}

      <div className="grid min-w-0 items-start gap-6 lg:grid-cols-3">
        <Section title={t("pol.candidates")} description={t("pol.candidates_help")}>
          <Panel>
            <ul className="flex flex-col divide-y text-body">
              {p.definition.candidates.map((c) => (
                <li key={c.flag} className="flex flex-col gap-1 px-4 py-2.5">
                  <code className="truncate text-mono">{c.flag}</code>
                  <span className="flex flex-wrap gap-1">
                    {c.variants.map((v) => (
                      <StatusBadge
                        key={v}
                        tone={v === (c.control ?? c.variants[0]) ? "neutral" : "brand"}
                        label={v === (c.control ?? c.variants[0]) ? t("pol.control_of", { v }) : v}
                      />
                    ))}
                  </span>
                </li>
              ))}
            </ul>
          </Panel>
        </Section>
        <Section title={t("pol.targets")} description={t("pol.targets_help")}>
          <Panel>
            <ul className="flex flex-col divide-y text-body">
              {p.definition.targets.map((g) => (
                <li key={g.key} className="flex items-baseline justify-between gap-4 px-4 py-2.5">
                  <span className="flex min-w-0 flex-col">
                    <span className="truncate font-medium">{g.key}</span>
                    <span className="truncate text-meta text-muted-foreground">
                      {g.kind === "conditioned"
                        ? t("pol.target_conditioned", { event: g.event ?? "" })
                        : g.kind === "cohort"
                          ? t("pol.target_cohort", { cohort: g.cohort ?? "" })
                          : t(`pol.target_${g.kind}` as MessageKey)}
                    </span>
                  </span>
                  <span className="shrink-0 text-meta tabular-nums">
                    {t("pol.weight", { w: g.weight })}
                  </span>
                </li>
              ))}
            </ul>
          </Panel>
        </Section>
        <Settings policy={p} canWrite={canWrite} />
      </div>

      {/* a policy never fitted has no models to show; the draft panel and "Fit now" say what to do */}
      {p.current_model != null && <Models policy={p} />}
    </div>
  );
}

function Settings({ policy: p, canWrite }: { policy: Policy; canWrite: boolean }) {
  const { env } = Route.useRouteContext();
  const update = useOpMutation("policies.update", {
    onSuccess: () => toast.success(t("pol.saved")),
    onError: (e) => toast.error(e),
  });
  const d = p.definition;
  const rows: [MessageKey, string][] = [
    ["pol.shares", sharesLabel(d)],
    [
      "pol.delta_source",
      d.delta_source === "observational"
        ? t("pol.source_observational")
        : t("pol.source_randomized"),
    ],
    ["pol.distance", d.distance ?? "sq_euclidean"],
    ["pol.min_margin", String(d.min_margin_z ?? 1)],
    ["pol.dwell", t("pol.days", { n: d.min_dwell_days ?? 7 })],
    ["pol.max_age", t("pol.days", { n: d.max_model_age_days ?? 14 })],
    ["pol.refit", d.refit === "manual" ? t("pol.refit_manual") : t("pol.refit_daily")],
  ];
  return (
    <Section title={t("pol.settings")} description={t("pol.settings_help")}>
      <Panel>
        <div className="flex items-center justify-between gap-4 border-b px-4 py-2.5 text-body">
          <span className="text-muted-foreground">{t("pol.preset")}</span>
          {canWrite ? (
            <Choice<Preset | "custom">
              label={t("pol.preset")}
              value={p.preset ?? "custom"}
              className="w-40"
              disabled={update.isPending}
              options={[
                ...PRESETS.map((x): [Preset, string] => [x, t(`pol.preset_${x}` as MessageKey)]),
                // custom shares (set through the API) show as such; picking it changes nothing
                ...(p.preset ? [] : [["custom", t("pol.custom")] as ["custom", string]]),
              ]}
              onChange={(preset) =>
                preset !== "custom" && update.mutate({ env_id: env.id, id: p.key, preset })
              }
            />
          ) : (
            <span>{p.preset ? t(`pol.preset_${p.preset}` as MessageKey) : t("pol.custom")}</span>
          )}
        </div>
        <dl className="flex flex-col divide-y text-body">
          {rows.map(([k, v]) => (
            <div key={k} className="flex min-w-0 items-baseline justify-between gap-4 px-4 py-2.5">
              <dt className="shrink-0 text-muted-foreground">{t(k)}</dt>
              <dd className="min-w-0 text-end tabular-nums">{v}</dd>
            </div>
          ))}
        </dl>
      </Panel>
    </Section>
  );
}

function Models({ policy: p }: { policy: Policy }) {
  const { project, env } = Route.useRouteContext();
  const ref = { env_id: env.id, id: p.key };
  const models = useOpQuery<{ models: PolicyModel[] }>("policies.models", { ...ref, limit: 20 });
  const current = useOpQuery<PolicyModel>("policies.model", ref, {
    enabled: p.current_model != null,
  });
  const space = useOpQuery<{ dims?: string[] }>("behavior_spaces.get", {
    project_id: project.id,
    id: p.definition.space,
  });
  const columns: Column<PolicyModel>[] = [
    {
      id: "version",
      header: t("pol.version"),
      cell: (m) => (
        <span className="flex items-center gap-2 whitespace-nowrap tabular-nums">
          <span className="font-medium">v{m.version}</span>
          {m.current && <StatusBadge tone="brand" label={t("pol.serving")} />}
        </span>
      ),
    },
    {
      id: "state",
      header: t("pol.state"),
      cell: (m) => (
        <StatusBadge
          tone={m.state === "ready" ? "success" : m.state === "blocked" ? "error" : "info"}
          label={t(`pol.model_${m.state}` as MessageKey)}
        />
      ),
    },
    {
      id: "source",
      header: t("pol.delta_source"),
      cell: (m) =>
        m.biased ? (
          <StatusBadge tone="warning" label={m.badge ?? t("pol.biased")} />
        ) : (
          <span className="text-muted-foreground">{t("pol.source_randomized")}</span>
        ),
    },
    {
      id: "fitted",
      header: t("pol.fitted"),
      cell: (m) => (
        <time dateTime={m.fitted_at} title={formatDateTime(m.fitted_at)}>
          {formatAgo(m.fitted_at)}
        </time>
      ),
    },
  ];
  return (
    <div className="flex min-w-0 flex-col gap-8">
      <Section title={t("pol.models")} description={t("pol.models_help")}>
        {models.isError ? (
          <QueryError error={models.error} retry={() => models.refetch()} className="" />
        ) : (
          <DataGrid
            id="policy-models"
            label={t("pol.models")}
            columns={columns}
            rows={models.isPending ? undefined : models.data.models}
            rowKey={(m) => m.id}
            loading={models.isPending}
            empty={
              <EmptyState title={t("pol.models_none")} description={t("pol.models_none_body")} />
            }
          />
        )}
      </Section>
      <Section title={t("pol.deltas")} description={t("pol.deltas_help")}>
        {current.data?.deltas ? (
          <Heatmap deltas={current.data.deltas} dims={space.data?.dims ?? []} />
        ) : current.isError ? (
          <QueryError error={current.error} retry={() => current.refetch()} className="" />
        ) : current.isPending && p.current_model != null ? (
          <ListSkeleton rows={4} />
        ) : (
          <Panel>
            <EmptyState title={t("pol.models_none")} description={t("pol.deltas_none")} />
          </Panel>
        )}
      </Section>
    </div>
  );
}

/** Rows: candidate variants; columns: behavior dims; cell color: the shrunk delta (brand up, destructive down). */
function Heatmap({ deltas, dims }: { deltas: NonNullable<PolicyModel["deltas"]>; dims: string[] }) {
  const scale = deltaScale(deltas);
  const rows = Object.entries(deltas).flatMap(([flag, vs]) =>
    Object.entries(vs).map(([variant, v]) => ({ flag, variant, ...v })),
  );
  const width = Math.max(0, ...rows.map((r) => r.delta.length));
  const dim = (i: number) => dims[i] ?? `pc${i + 1}`;
  return (
    <Panel className="overflow-x-auto">
      <table className="w-full text-body" aria-label={t("pol.deltas")}>
        <thead>
          <tr className="h-8 border-b text-micro text-muted-foreground uppercase">
            <th className="px-4 text-start font-medium">{t("pol.variant")}</th>
            <th className="px-3 text-end font-medium">{t("pol.units")}</th>
            {Array.from({ length: width }, (_, i) => (
              <th key={dim(i)} className="px-2 text-center font-medium normal-case" title={dim(i)}>
                <span className="block max-w-24 truncate text-mono">{dim(i)}</span>
              </th>
            ))}
          </tr>
        </thead>
        <tbody className="divide-y">
          {rows.map((r) => (
            <tr key={`${r.flag}:${r.variant}`} className="h-10">
              <td className="px-4">
                <span className="flex items-center gap-2 whitespace-nowrap">
                  <code className="text-mono">{r.variant}</code>
                  <span className="text-meta text-muted-foreground">{r.flag}</span>
                  {!r.exploitable && <StatusBadge tone="neutral" label={t("pol.learning_short")} />}
                </span>
              </td>
              <td className="px-3 text-end tabular-nums">{formatNumber(r.n)}</td>
              {r.delta.map((x, i) => (
                <td key={dim(i)} className="px-1 py-1">
                  <span
                    className={cn(
                      "flex h-8 items-center justify-center rounded-sm text-meta tabular-nums",
                      Math.abs(x) / scale > 0.55 && "text-primary-foreground",
                    )}
                    style={{
                      background: `color-mix(in oklab, var(--${x >= 0 ? "brand" : "destructive"}) ${Math.round((Math.abs(x) / scale) * 85)}%, transparent)`,
                    }}
                    title={`${dim(i)}: ${x.toFixed(3)}`}
                  >
                    {x > 0 ? "+" : x < 0 ? "−" : ""}
                    {Math.abs(x).toFixed(2)}
                  </span>
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </Panel>
  );
}
