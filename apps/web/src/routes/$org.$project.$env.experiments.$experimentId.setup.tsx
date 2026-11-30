// Setup of an experiment: a draft edits every field (`experiments.update`) in the sections of the wizard; once it
// started the setup is frozen (05 §8.1) and reads as a summary of what it measures and how.
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import {
  AnalysisFields,
  AssignmentFields,
  BasicsFields,
  type Draft,
  draftOf,
  inputOf,
  MetricsFields,
  problems,
} from "@/components/experiments/fields";
import { Panel, Section } from "@/components/page";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Experiment, Metric } from "@/lib/experiments";
import { formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/experiments/$experimentId/setup")({
  component: Setup,
});

function Setup() {
  const { project, env } = Route.useRouteContext();
  const { experimentId } = Route.useParams();
  const e = useOpQuery<Experiment>("experiments.get", { env_id: env.id, id: experimentId })
    .data as Experiment;
  if (e.status === "draft" && can(project, "experiments:write"))
    return <EditDraft key={e.updated_at} experiment={e} />;
  return <Summary experiment={e} />;
}

function EditDraft({ experiment: e }: { experiment: Experiment }) {
  const { project, env } = Route.useRouteContext();
  const [draft, setDraft] = useState<Draft>(() => draftOf(e));
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setDraft((d) => ({ ...d, [k]: v }));
  const save = useOpMutation("experiments.update", {
    onSuccess: () => toast.success(t("exp.saved")),
  });
  const p = problems(draft);
  const all = [...p.basics, ...p.assignment, ...p.metrics, ...p.analysis];
  const sections = [
    [
      "exp.step_basics",
      "exp.step_basics_help",
      <BasicsFields key="b" draft={draft} set={set} keyLocked />,
    ],
    [
      "exp.step_assignment",
      "exp.step_assignment_help",
      <AssignmentFields
        key="a"
        draft={draft}
        set={set}
        envId={env.id}
        flagLocked
        canWriteFlags={can(project, "flags:write")}
      />,
    ],
    [
      "exp.step_metrics",
      "exp.step_metrics_help",
      <MetricsFields key="m" draft={draft} set={set} projectId={project.id} canCreate />,
    ],
    [
      "exp.step_analysis",
      "exp.step_analysis_help",
      <AnalysisFields key="n" draft={draft} set={set} envId={env.id} />,
    ],
  ] as const;

  return (
    <div className="flex max-w-[640px] flex-col gap-8">
      {sections.map(([title, help, body]) => (
        <Section key={title} title={t(title)} description={t(help)} bordered>
          <div className="p-4">{body}</div>
        </Section>
      ))}
      <div className="sticky bottom-4 z-10 flex flex-wrap items-center gap-3 rounded-xl border bg-popover px-4 py-3 shadow-float">
        {all.length > 0 ? (
          <span role="alert" className="min-w-0 flex-1 text-destructive-foreground text-meta">
            {all.join(" · ")}
          </span>
        ) : (
          <span className="min-w-0 flex-1 text-meta text-muted-foreground">
            {t("exp.draft_hint")}
          </span>
        )}
        {save.isError && (
          <span role="alert" className="text-destructive-foreground text-meta">
            {errorMessage(save.error)}
          </span>
        )}
        <Button
          disabled={all.length > 0}
          loading={save.isPending}
          onClick={() => save.mutate({ env_id: env.id, id: e.key, ...inputOf(draft) })}
        >
          {t("common.save")}
        </Button>
      </div>
    </div>
  );
}

function Summary({ experiment: e }: { experiment: Experiment }) {
  const { project } = Route.useRouteContext();
  const metrics = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const name = (id: string) => metrics.data?.metrics.find((m) => m.id === id)?.name ?? id;
  const a = e.analysis;
  const groups: [MessageKey, [MessageKey, string][]][] = [
    [
      "exp.step_assignment",
      [
        ["exp.flag", e.flag_key ?? "—"],
        ["exp.rule", e.rule_id],
        ["exp.control", e.control_variant],
        ["exp.unit", e.unit],
        ["exp.layer", e.layer_id ?? t("exp.layer_none")],
        [
          "exp.split",
          (e.frozen?.split ?? []).map(([v, w]) => `${v} ${w / 1000}%`).join(" / ") || "—",
        ],
      ],
    ],
    [
      "exp.step_metrics",
      [
        ["exp.primary", name(e.primary_metric_id)],
        ["exp.secondary", e.secondary_metric_ids.map(name).join(", ") || "—"],
        ["exp.guardrails", e.guardrail_metric_ids.map(name).join(", ") || "—"],
        ["exp.stop_on_guardrail", e.stop_on_guardrail ? t("exp.yes") : t("exp.no")],
      ],
    ],
    [
      "exp.step_analysis",
      [
        ["exp.engine", t(`exp.engine_${a.engine ?? "frequentist"}` as MessageKey)],
        ["exp.alpha", String(a.alpha ?? 0.05)],
        ["exp.sequential", a.sequential === false ? t("exp.no") : t("exp.yes")],
        ["exp.cuped", a.cuped === false ? t("exp.no") : t("exp.yes")],
        ["exp.correction", t(`exp.correction_${a.correction ?? "holm"}` as MessageKey)],
      ],
    ],
  ];
  return (
    <div className="flex max-w-[960px] flex-col gap-6">
      {e.status !== "draft" && (
        <Alert variant="info">
          <AlertTitle>{t("exp.frozen_title")}</AlertTitle>
          <AlertDescription>
            {e.started_at
              ? t("exp.frozen_body", { when: formatDateTime(e.started_at) })
              : t("exp.read_only")}
          </AlertDescription>
        </Alert>
      )}
      <div className="grid gap-6 lg:grid-cols-3">
        {groups.map(([title, rows]) => (
          <Section key={title} title={t(title)}>
            <Panel>
              <dl className="flex flex-col divide-y text-body">
                {rows.map(([k, v]) => (
                  <div
                    key={k}
                    className="flex min-w-0 items-baseline justify-between gap-4 px-4 py-2.5"
                  >
                    <dt className="shrink-0 text-muted-foreground">{t(k)}</dt>
                    <dd className="min-w-0 truncate text-end" title={v}>
                      {v}
                    </dd>
                  </div>
                ))}
              </dl>
            </Panel>
          </Section>
        ))}
      </div>
    </div>
  );
}
