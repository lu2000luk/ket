// New experiment wizard (05 §8.1): basics, assignment, metrics, analysis, then a review; each step says what it
// still needs, the step rail allows going back. "Create draft" stores it (`experiments.create`), "Create and start"
// also starts it (`experiments.start`). `?flag=` preselects the flag (from a flag's Experiments panel). A metric or
// splitting rule it lacks is created in place, over the wizard; the half-built draft survives a reload (session).
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Check } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import {
  AnalysisFields,
  AssignmentFields,
  BasicsFields,
  type Draft,
  emptyDraft,
  inputOf,
  MetricsFields,
  problems,
} from "@/components/experiments/fields";
import { SplitRuleDialog } from "@/components/flags/split-rule-dialog";
import { Page, PageHeader, Panel } from "@/components/page";
import { EmptyState } from "@/components/states";
import { Button } from "@/components/ui/button";
import { invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { type Experiment, keyFromName, type Metric } from "@/lib/experiments";
import type { EnvFlag } from "@/lib/flags";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/experiments/new")({
  validateSearch: (s: Record<string, unknown>): { flag?: string } =>
    typeof s.flag === "string" && s.flag ? { flag: s.flag } : {},
  component: NewExperiment,
});

const STEPS = ["basics", "assignment", "metrics", "analysis", "review"] as const;
type Step = (typeof STEPS)[number];

const draftKey = (envId: string) => `ket:experiment-draft:${envId}`;

/** The draft of this env kept in the session, unless `?flag=` asks for another flag. */
function storedDraft(envId: string, flag?: string): { draft: Draft; step: Step } | null {
  try {
    const v = JSON.parse(sessionStorage.getItem(draftKey(envId)) ?? "null");
    if (!v?.draft || (flag && v.draft.flag !== flag)) return null;
    return {
      draft: { ...emptyDraft(), ...v.draft },
      step: STEPS.includes(v.step) ? v.step : "basics",
    };
  } catch {
    return null;
  }
}

function NewExperiment() {
  const { org, project, env } = Route.useRouteContext();
  const { flag } = Route.useSearch();
  const navigate = useNavigate();
  const api = useApi();
  const qc = useQueryClient();
  const [stored] = useState(() => storedDraft(env.id, flag));
  const [draft, setDraft] = useState<Draft>(() => stored?.draft ?? emptyDraft(flag ?? ""));
  const [step, setStep] = useState<Step>(stored?.step ?? "basics");
  const [fixRule, setFixRule] = useState<string | null | false>(false);
  useEffect(() => {
    try {
      sessionStorage.setItem(draftKey(env.id), JSON.stringify({ draft, step }));
    } catch {
      // private mode or full storage: the wizard still works, only a reload loses it
    }
  }, [env.id, draft, step]);
  const base = `/${org.slug}/${project.slug}/${env.slug}/experiments`;
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) =>
    setDraft((d) => {
      const next = { ...d, [k]: v };
      // the key follows the name until it is edited
      if (k === "name" && !d.keyEdited) next.key = keyFromName(String(v)).replace(/\./g, "-");
      return next;
    });
  const p = problems(draft);
  const done = (s: Step) => s !== "review" && p[s].length === 0;
  const ready = STEPS.every((s) => s === "review" || done(s));
  const i = STEPS.indexOf(step);
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const flagQ = useOpQuery<EnvFlag>(
    "flags.get",
    { env_id: env.id, key: draft.flag },
    { enabled: draft.flag !== "" },
  );
  const canWriteFlags = can(project, "flags:write");

  const create = useMutation({
    mutationFn: async (start: boolean) => {
      const e = await api.op<Experiment>("experiments.create", {
        env_id: env.id,
        key: draft.key,
        flag: draft.flag,
        ...inputOf(draft),
      });
      // the draft exists once create returns: a failed start must not make a retry create it twice
      const startError = start
        ? await api.op("experiments.start", { env_id: env.id, id: e.key }).then(
            () => null,
            (err: unknown) => err,
          )
        : null;
      return { e, startError };
    },
    onSuccess: ({ e, startError }, start) => {
      try {
        sessionStorage.removeItem(draftKey(env.id));
      } catch {
        // storage blocked: nothing was kept
      }
      void invalidateOp(qc, "experiments.list", { env_id: env.id });
      if (startError) toast.error(startError, t("exp.start_failed", { name: e.name }));
      else
        toast.success(
          start ? t("exp.created_started", { name: e.name }) : t("exp.created", { name: e.name }),
        );
      void navigate({ href: `${base}/${encodeURIComponent(e.key)}` });
    },
  });

  if (!can(project, "experiments:write"))
    return (
      <Page>
        <PageHeader
          title={t("exp.new")}
          breadcrumb={[{ label: t("exp.title"), href: base }, { label: t("exp.new") }]}
        />
        <EmptyState title={t("exp.no_write")} />
      </Page>
    );

  const metricName = (id: string) =>
    metrics.data?.metrics.find((m) => m.id === id || m.key === id)?.name ?? id;
  const body: Record<Step, ReactNode> = {
    basics: <BasicsFields draft={draft} set={set} />,
    assignment: (
      <AssignmentFields draft={draft} set={set} envId={env.id} canWriteFlags={canWriteFlags} />
    ),
    metrics: <MetricsFields draft={draft} set={set} projectId={project.id} canCreate />,
    analysis: <AnalysisFields draft={draft} set={set} envId={env.id} />,
    review: (
      <dl className="flex flex-col divide-y rounded-lg border text-body">
        {(
          [
            ["exp.name", draft.name],
            ["exp.key", draft.key],
            ["exp.flag", draft.flag],
            ["exp.rule", draft.rule_id],
            ["exp.control", draft.control_variant || t("exp.control_default")],
            ["exp.primary", metricName(draft.primary_metric)],
            ["exp.secondary", draft.secondary_metrics.map(metricName).join(", ") || "—"],
            ["exp.guardrails", draft.guardrail_metrics.map(metricName).join(", ") || "—"],
            ["exp.engine", t(`exp.engine_${draft.engine}` as MessageKey)],
            ["exp.alpha", draft.alpha],
          ] as [MessageKey, string][]
        ).map(([k, v]) => (
          <div key={k} className="flex min-w-0 items-baseline justify-between gap-4 px-4 py-2.5">
            <dt className="shrink-0 text-muted-foreground">{t(k)}</dt>
            <dd className="min-w-0 truncate text-end" title={v}>
              {v || "—"}
            </dd>
          </div>
        ))}
      </dl>
    ),
  };

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("exp.title"), href: base }, { label: t("exp.new") }]}
        title={t("exp.new")}
      />
      <div className="grid min-w-0 items-start gap-6 md:grid-cols-[200px_minmax(0,640px)]">
        <nav aria-label={t("exp.steps")}>
          <ol className="flex gap-1 overflow-x-auto md:flex-col">
            {STEPS.map((s, n) => {
              const current = s === step;
              // a check only on steps already passed: a valid default ahead is not "done" yet
              const complete = n < STEPS.indexOf(step) && done(s);
              return (
                <li key={s}>
                  <button
                    type="button"
                    aria-current={current ? "step" : undefined}
                    onClick={() => setStep(s)}
                    className={cn(
                      "flex h-8 w-full items-center gap-2 whitespace-nowrap rounded-lg px-2 text-start text-body outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring",
                      current ? "bg-muted font-medium text-foreground" : "text-muted-foreground",
                    )}
                  >
                    <span
                      aria-hidden
                      className={cn(
                        "flex size-5 shrink-0 items-center justify-center rounded-full border text-micro tabular-nums",
                        complete && "border-brand bg-brand text-primary-foreground",
                        current && !complete && "border-foreground text-foreground",
                      )}
                    >
                      {complete ? <Check className="size-3" /> : n + 1}
                    </span>
                    {t(`exp.step_${s}` as MessageKey)}
                  </button>
                </li>
              );
            })}
          </ol>
        </nav>
        <Panel>
          <section aria-label={t(`exp.step_${step}` as MessageKey)} className="flex flex-col">
            <div className="flex flex-col gap-0.5 border-b p-4">
              <h2 className="text-section">{t(`exp.step_${step}` as MessageKey)}</h2>
              <p className="text-meta text-muted-foreground">
                {t(`exp.step_${step}_help` as MessageKey)}
              </p>
            </div>
            <div className="p-4">{body[step]}</div>
            <div className="flex flex-wrap items-center gap-2 border-t p-4">
              {step !== "review" && p[step].length > 0 && (
                <span className="min-w-0 flex-1 text-meta text-muted-foreground">
                  {p[step].join(" · ")}
                </span>
              )}
              {create.isError && (
                <ErrorFix
                  className="flex-1"
                  error={create.error}
                  fixes={
                    canWriteFlags && flagQ.data
                      ? {
                          rule_not_split: () => setFixRule(draft.rule_id),
                          rule_missing: () => setFixRule(null),
                        }
                      : undefined
                  }
                />
              )}
              <div className="ms-auto flex gap-2">
                {i > 0 && (
                  <Button variant="ghost" onClick={() => setStep(STEPS[i - 1])}>
                    {t("exp.back")}
                  </Button>
                )}
                {step === "review" ? (
                  <>
                    <Button
                      variant="outline"
                      disabled={!ready}
                      loading={create.isPending && create.variables === false}
                      onClick={() => create.mutate(false)}
                    >
                      {t("exp.create_draft")}
                    </Button>
                    <Button
                      disabled={!ready}
                      loading={create.isPending && create.variables === true}
                      onClick={() => create.mutate(true)}
                    >
                      {t("exp.create_start")}
                    </Button>
                  </>
                ) : (
                  <Button disabled={!done(step)} onClick={() => setStep(STEPS[i + 1])}>
                    {t("exp.next")}
                  </Button>
                )}
              </div>
            </div>
          </section>
        </Panel>
      </div>
      {fixRule !== false && flagQ.data && (
        <SplitRuleDialog
          flag={flagQ.data}
          ruleId={fixRule}
          onClose={() => setFixRule(false)}
          onSaved={(id) => {
            set("rule_id", id);
            // the experiment is checked again on the next create
            create.reset();
          }}
        />
      )}
    </Page>
  );
}
