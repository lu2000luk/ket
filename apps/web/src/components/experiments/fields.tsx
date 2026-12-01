// The setup of an experiment (05 §8.1, §8.4), shared by the wizard (`/experiments/new`) and the setup tab of a
// draft: basics, assignment (flag, rule, control, layer), metrics (primary, secondary, guardrails) and analysis
// (engine, alpha, sequential, CUPED, correction, guardrail stop) with the power calculator (`experiments.power`).

import { useMutation } from "@tanstack/react-query";
import { Plus } from "lucide-react";
import { useId, useState } from "react";
import { MetricSheet } from "@/components/experiments/metric-sheet";
import { Choice } from "@/components/flags/choice";
import { CreateFlagDialog } from "@/components/flags/create-flag-dialog";
import { SplitRuleDialog } from "@/components/flags/split-rule-dialog";
import { EntityIcon } from "@/components/icons/entity-icon";
import { EmptyState } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useApi, useOpQuery } from "@/lib/api";
import type { Experiment, Metric } from "@/lib/experiments";
import { describeServe, type EnvFlag, type Rule, ruleServe } from "@/lib/flags";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { cn } from "@/lib/utils";

export interface Draft {
  name: string;
  key: string;
  keyEdited: boolean;
  hypothesis: string;
  flag: string;
  rule_id: string;
  control_variant: string;
  layer: string;
  primary_metric: string;
  secondary_metrics: string[];
  guardrail_metrics: string[];
  engine: "frequentist" | "bayesian";
  alpha: string;
  sequential: boolean;
  cuped: boolean;
  correction: "holm" | "bh" | "none";
  stop_on_guardrail: boolean;
  holdout_opt_out: boolean;
}

export const EXP_KEY = /^[a-z0-9_-]{1,64}$/;

export function emptyDraft(flag = ""): Draft {
  return {
    name: "",
    key: "",
    keyEdited: false,
    hypothesis: "",
    flag,
    rule_id: "",
    control_variant: "",
    layer: "",
    primary_metric: "",
    secondary_metrics: [],
    guardrail_metrics: [],
    engine: "frequentist",
    alpha: "0.05",
    sequential: true,
    cuped: true,
    correction: "holm",
    stop_on_guardrail: false,
    holdout_opt_out: false,
  };
}

/** A draft from a stored experiment (the setup tab), metric ids as stored. */
export function draftOf(e: Experiment): Draft {
  return {
    ...emptyDraft(e.flag_key ?? ""),
    name: e.name,
    key: e.key,
    keyEdited: true,
    hypothesis: e.hypothesis ?? "",
    rule_id: e.rule_id,
    control_variant: e.control_variant,
    layer: e.layer_id ?? "",
    primary_metric: e.primary_metric_id,
    secondary_metrics: e.secondary_metric_ids,
    guardrail_metrics: e.guardrail_metric_ids,
    engine: e.analysis.engine ?? "frequentist",
    alpha: String(e.analysis.alpha ?? 0.05),
    sequential: e.analysis.sequential ?? true,
    cuped: e.analysis.cuped ?? true,
    correction: e.analysis.correction ?? "holm",
    stop_on_guardrail: e.stop_on_guardrail,
    holdout_opt_out: e.holdout_opt_out ?? false,
  };
}

const alphaOk = (s: string) => {
  const n = Number(s);
  return s.trim() !== "" && n > 0 && n <= 0.5;
};

/** What each step still needs, as messages (empty = the step is complete). */
export function problems(
  d: Draft,
): Record<"basics" | "assignment" | "metrics" | "analysis", string[]> {
  return {
    basics: [
      !d.name.trim() && t("exp.problem_name"),
      !EXP_KEY.test(d.key) && t("exp.problem_key"),
    ].filter(Boolean) as string[],
    assignment: [!d.flag && t("exp.problem_flag"), !d.rule_id && t("exp.problem_rule")].filter(
      Boolean,
    ) as string[],
    metrics: [!d.primary_metric && t("exp.problem_metric")].filter(Boolean) as string[],
    analysis: [!alphaOk(d.alpha) && t("exp.problem_alpha")].filter(Boolean) as string[],
  };
}

/** The editable fields of `experiments.create` / `experiments.update` from a draft. */
export function inputOf(d: Draft) {
  return {
    name: d.name.trim(),
    ...(d.hypothesis.trim() ? { hypothesis: d.hypothesis.trim() } : {}),
    rule_id: d.rule_id,
    ...(d.control_variant ? { control_variant: d.control_variant } : {}),
    ...(d.layer ? { layer: d.layer } : {}),
    primary_metric: d.primary_metric,
    secondary_metrics: d.secondary_metrics,
    guardrail_metrics: d.guardrail_metrics,
    stop_on_guardrail: d.stop_on_guardrail,
    holdout_opt_out: d.holdout_opt_out,
    analysis: {
      engine: d.engine,
      alpha: Number(d.alpha),
      sequential: d.sequential,
      cuped: d.cuped,
      correction: d.correction,
    },
  };
}

/** A rule an experiment can run on: it splits traffic between at least two variants. */
export const splits = (r: Rule) => (r.split?.length ?? 0) >= 2;

type SetField = <K extends keyof Draft>(k: K, v: Draft[K]) => void;

export function BasicsFields({
  draft: d,
  set,
  keyLocked,
}: {
  draft: Draft;
  set: SetField;
  keyLocked?: boolean;
}) {
  return (
    <div className="flex flex-col gap-4">
      <Field>
        <FieldLabel>{t("exp.name")}</FieldLabel>
        <Input
          value={d.name}
          onChange={(e) => set("name", e.target.value)}
          autoFocus={!keyLocked}
        />
      </Field>
      <Field>
        <FieldLabel>{t("exp.key")}</FieldLabel>
        <Input
          className="font-mono"
          value={d.key}
          disabled={keyLocked}
          aria-invalid={d.key !== "" && !EXP_KEY.test(d.key) ? true : undefined}
          onChange={(e) => {
            set("keyEdited", true);
            set("key", e.target.value);
          }}
        />
        <FieldDescription>{keyLocked ? t("exp.key_locked") : t("exp.key_help")}</FieldDescription>
      </Field>
      <Field>
        <FieldLabel>
          {t("exp.hypothesis")} <span className="text-muted-foreground">{t("flags.optional")}</span>
        </FieldLabel>
        <Textarea
          rows={3}
          placeholder={t("exp.hypothesis_placeholder")}
          value={d.hypothesis}
          onChange={(e) => set("hypothesis", e.target.value)}
        />
      </Field>
    </div>
  );
}

export function AssignmentFields({
  draft: d,
  set,
  envId,
  flagLocked,
  canWriteFlags,
}: {
  draft: Draft;
  set: SetField;
  envId: string;
  flagLocked?: boolean;
  /** may write flags: "New flag" in place, and a rule that does not split gets "Create splitting rule" */
  canWriteFlags?: boolean;
}) {
  const [fixing, setFixing] = useState(false);
  const [newFlag, setNewFlag] = useState(false);
  const flags = useOpQuery<{ flags: EnvFlag[] }>("flags.list", { env_id: envId, limit: 200 });
  const flag = useOpQuery<EnvFlag>(
    "flags.get",
    { env_id: envId, key: d.flag },
    { enabled: d.flag !== "" },
  );
  const layers = useOpQuery<{
    layers: { id: string; key: string; name: string | null; kind: string }[];
  }>("layers.list", { env_id: envId, limit: 100 });
  const f = flag.data;
  // only rules: the server splits an experiment by one of them, never by the default
  const rules: [string, string][] = (f?.rules ?? [])
    .filter((r) => r.id)
    .map((r, i): [string, string] => [
      r.id as string,
      `${t("flags.rule_n", { n: i + 1 })}${r.name ? ` · ${r.name}` : ""} — ${describeServe(ruleServe(r))}`,
    ]);
  const chosen = f?.rules.findIndex((r) => r.id === d.rule_id) ?? -1;
  const notSplit = f && chosen >= 0 && !splits(f.rules[chosen]);
  const noneSplit = f && chosen < 0 && !f.rules.some(splits);
  return (
    <div className="flex flex-col gap-4">
      <Field>
        <div className="flex w-full items-center justify-between gap-2">
          <FieldLabel>{t("exp.flag")}</FieldLabel>
          {canWriteFlags && !flagLocked && (
            <Button type="button" size="xs" variant="ghost" onClick={() => setNewFlag(true)}>
              <Plus aria-hidden />
              {t("flags.new")}
            </Button>
          )}
        </div>
        <Choice
          label={t("exp.flag")}
          value={d.flag || null}
          disabled={flagLocked}
          options={(flags.data?.flags ?? [])
            .filter((x) => !x.archived_at)
            .map((x) => [x.key, x.name && x.name !== x.key ? `${x.name} (${x.key})` : x.key])}
          iconOf={(k) => (
            <EntityIcon icon={flags.data?.flags.find((x) => x.key === k)?.icon} kind="flag" />
          )}
          onChange={(v) => {
            set("flag", v);
            set("rule_id", "");
            set("control_variant", "");
          }}
        />
        <FieldDescription>{t("exp.flag_help")}</FieldDescription>
        {newFlag && (
          <CreateFlagDialog
            open
            onOpenChange={setNewFlag}
            onCreated={(key) => {
              set("flag", key);
              set("rule_id", "");
              set("control_variant", "");
            }}
          />
        )}
      </Field>
      <Field>
        <FieldLabel>{t("exp.rule")}</FieldLabel>
        <Choice
          label={t("exp.rule")}
          value={d.rule_id || null}
          disabled={!f}
          options={rules}
          onChange={(v) => set("rule_id", v)}
        />
        {notSplit || noneSplit ? (
          <p
            role={notSplit ? "alert" : undefined}
            className={cn(
              "flex flex-wrap items-center gap-x-3 gap-y-1 text-meta",
              notSplit ? "text-destructive-foreground" : "text-muted-foreground",
            )}
          >
            {notSplit ? t("exp.rule_not_split", { n: chosen + 1 }) : t("exp.rule_none_split")}
            {canWriteFlags && (
              <Button size="xs" variant="outline" onClick={() => setFixing(true)}>
                {t("fix.split_rule")}
              </Button>
            )}
          </p>
        ) : (
          <FieldDescription>{t("exp.rule_help")}</FieldDescription>
        )}
        {fixing && f && (
          <SplitRuleDialog
            flag={f}
            ruleId={chosen >= 0 ? d.rule_id : null}
            onClose={() => setFixing(false)}
            onSaved={(id) => set("rule_id", id)}
          />
        )}
      </Field>
      <Field>
        <FieldLabel>
          {t("exp.control")} <span className="text-muted-foreground">{t("flags.optional")}</span>
        </FieldLabel>
        <Choice
          label={t("exp.control")}
          value={d.control_variant || null}
          disabled={!f}
          options={(f?.variants ?? []).map((v) => [v.key, v.key])}
          onChange={(v) => set("control_variant", v)}
        />
        <FieldDescription>{t("exp.control_help")}</FieldDescription>
      </Field>
      <Field>
        <FieldLabel>
          {t("exp.layer")} <span className="text-muted-foreground">{t("flags.optional")}</span>
        </FieldLabel>
        <Choice
          label={t("exp.layer")}
          value={d.layer || "-"}
          options={[
            ["-", t("exp.layer_none")],
            ...(layers.data?.layers ?? [])
              .filter((l) => l.kind === "layer")
              .map((l): [string, string] => [l.key, l.name ?? l.key]),
          ]}
          onChange={(v) => set("layer", v === "-" ? "" : v)}
        />
        <FieldDescription>{t("exp.layer_help")}</FieldDescription>
      </Field>
      <Label className="flex items-start gap-3">
        <Switch checked={d.holdout_opt_out} onCheckedChange={(c) => set("holdout_opt_out", c)} />
        <span className="flex flex-col">
          <span>{t("exp.holdout_opt_out")}</span>
          <span className="font-normal text-meta text-muted-foreground">
            {t("exp.holdout_opt_out_help")}
          </span>
        </span>
      </Label>
    </div>
  );
}

/** A small "New metric" next to a picker's label; the sheet opens over the form, which keeps its state. */
function NewMetric({ label, onClick }: { label: string; onClick: () => void }) {
  return (
    <Button type="button" size="xs" variant="ghost" aria-label={label} onClick={onClick}>
      <Plus aria-hidden />
      {t("exp.metric_new")}
    </Button>
  );
}

function MetricChecks({
  label,
  metrics,
  value,
  exclude,
  onChange,
  onNew,
}: {
  label: string;
  metrics: Metric[];
  value: string[];
  exclude: string;
  onChange: (v: string[]) => void;
  onNew?: () => void;
}) {
  const shown = metrics.filter((m) => m.id !== exclude && m.key !== exclude);
  const id = useId();
  return (
    // named by the label alone, not the legend: the legend also holds the "New metric" button
    <fieldset aria-labelledby={id} className="flex flex-col gap-2">
      <legend className="mb-1 flex w-full items-center justify-between gap-2">
        <span id={id} className="font-medium text-body">
          {label}
        </span>
        {onNew && <NewMetric label={t("exp.metric_new_for", { field: label })} onClick={onNew} />}
      </legend>
      {shown.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("exp.metrics_none_other")}</p>
      ) : (
        <ul className="flex flex-col divide-y rounded-lg border">
          {shown.map((m) => {
            const on = value.includes(m.id) || value.includes(m.key);
            return (
              <li key={m.id}>
                <Label className="flex items-center gap-3 px-3 py-2 font-normal">
                  <Checkbox
                    checked={on}
                    onCheckedChange={(c) =>
                      onChange(
                        c ? [...value, m.id] : value.filter((x) => x !== m.id && x !== m.key),
                      )
                    }
                  />
                  <span className="min-w-0 flex-1 truncate">{m.name}</span>
                  <code className="text-mono text-muted-foreground">{m.key}</code>
                </Label>
              </li>
            );
          })}
        </ul>
      )}
    </fieldset>
  );
}

type MetricSlot = "primary" | "secondary" | "guardrail";

export function MetricsFields({
  draft: d,
  set,
  projectId,
  canCreate,
}: {
  draft: Draft;
  set: SetField;
  projectId: string;
  /** offer "New metric" in place: the sheet opens over the form and the new metric is selected where it was asked */
  canCreate?: boolean;
}) {
  const q = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: projectId,
    limit: 200,
  });
  const [creating, setCreating] = useState<MetricSlot | null>(null);
  const metrics = q.data?.metrics ?? [];
  const select = (m: Metric) => {
    if (creating === "primary") set("primary_metric", m.id);
    if (creating === "secondary") set("secondary_metrics", [...d.secondary_metrics, m.id]);
    if (creating === "guardrail") set("guardrail_metrics", [...d.guardrail_metrics, m.id]);
  };
  const sheet = creating && (
    <MetricSheet
      projectId={projectId}
      metric={null}
      onClose={() => setCreating(null)}
      onCreated={select}
    />
  );
  if (q.isSuccess && metrics.length === 0)
    return (
      <>
        <EmptyState
          title={t("exp.metrics_none")}
          action={
            canCreate && (
              <Button variant="outline" onClick={() => setCreating("primary")}>
                <Plus aria-hidden />
                {t("exp.metric_new")}
              </Button>
            )
          }
        />
        {sheet}
      </>
    );
  const onNew = (slot: MetricSlot) => (canCreate ? () => setCreating(slot) : undefined);
  return (
    <div className="flex flex-col gap-5">
      <Field>
        <div className="flex w-full items-center justify-between gap-2">
          <FieldLabel>{t("exp.primary")}</FieldLabel>
          {canCreate && (
            <NewMetric
              label={t("exp.metric_new_for", { field: t("exp.primary") })}
              onClick={() => setCreating("primary")}
            />
          )}
        </div>
        <Choice
          label={t("exp.primary")}
          value={
            metrics.find((m) => m.id === d.primary_metric || m.key === d.primary_metric)?.id ?? null
          }
          options={metrics.map((m) => [m.id, `${m.name} (${m.key})`])}
          onChange={(v) => set("primary_metric", v)}
        />
        <FieldDescription>{t("exp.primary_help")}</FieldDescription>
      </Field>
      <MetricChecks
        label={t("exp.secondary")}
        metrics={metrics}
        value={d.secondary_metrics}
        exclude={d.primary_metric}
        onChange={(v) => set("secondary_metrics", v)}
        onNew={onNew("secondary")}
      />
      <MetricChecks
        label={t("exp.guardrails")}
        metrics={metrics}
        value={d.guardrail_metrics}
        exclude={d.primary_metric}
        onChange={(v) => set("guardrail_metrics", v)}
        onNew={onNew("guardrail")}
      />
      <Label className="flex items-start gap-3">
        <Switch
          checked={d.stop_on_guardrail}
          onCheckedChange={(c) => set("stop_on_guardrail", c)}
        />
        <span className="flex flex-col">
          <span>{t("exp.stop_on_guardrail")}</span>
          <span className="font-normal text-meta text-muted-foreground">
            {t("exp.stop_on_guardrail_help")}
          </span>
        </span>
      </Label>
      {sheet}
    </div>
  );
}

interface Power {
  n_per_arm: number | null;
  n_total: number | null;
  baseline_units?: number | null;
  mean: number;
}

export function AnalysisFields({
  draft: d,
  set,
  envId,
}: {
  draft: Draft;
  set: SetField;
  envId: string;
}) {
  const api = useApi();
  const [mde, setMde] = useState("5");
  const power = useMutation({
    mutationFn: () =>
      api.op<Power>("experiments.power", {
        env_id: envId,
        metric: d.primary_metric,
        mde: Number(mde) / 100,
        alpha: Number(d.alpha),
      }),
  });
  return (
    <div className="flex flex-col gap-5">
      <RadioGroup
        aria-label={t("exp.engine")}
        className="flex flex-col gap-2"
        value={d.engine}
        onValueChange={(v) => set("engine", v as Draft["engine"])}
      >
        {(["frequentist", "bayesian"] as const).map((e) => (
          <Label
            key={e}
            className="flex items-start gap-3 rounded-lg border p-3 font-normal has-data-checked:border-brand"
          >
            <Radio value={e} className="mt-0.5" />
            <span className="flex flex-col gap-0.5">
              <span className="font-medium">{t(`exp.engine_${e}` as MessageKey)}</span>
              <span className="text-meta text-muted-foreground">
                {t(`exp.engine_${e}_help` as MessageKey)}
              </span>
            </span>
          </Label>
        ))}
      </RadioGroup>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field>
          <FieldLabel>{t("exp.alpha")}</FieldLabel>
          <Input
            type="number"
            min={0.001}
            max={0.5}
            step={0.01}
            className="text-end tabular-nums"
            value={d.alpha}
            aria-invalid={!alphaOk(d.alpha) ? true : undefined}
            onChange={(e) => set("alpha", e.target.value)}
          />
          <FieldDescription>{t("exp.alpha_help")}</FieldDescription>
        </Field>
        <Field>
          <FieldLabel>{t("exp.correction")}</FieldLabel>
          <Choice
            label={t("exp.correction")}
            value={d.correction}
            options={[
              ["holm", t("exp.correction_holm")],
              ["bh", t("exp.correction_bh")],
              ["none", t("exp.correction_none")],
            ]}
            onChange={(v) => set("correction", v)}
          />
        </Field>
      </div>
      {(
        [
          ["sequential", "exp.sequential", "exp.sequential_help"],
          ["cuped", "exp.cuped", "exp.cuped_help"],
        ] as const
      ).map(([k, label, help]) => (
        <Label key={k} className="flex items-start gap-3">
          <Switch checked={d[k]} onCheckedChange={(c) => set(k, c)} />
          <span className="flex flex-col">
            <span>{t(label)}</span>
            <span className="font-normal text-meta text-muted-foreground">{t(help)}</span>
          </span>
        </Label>
      ))}
      <section aria-label={t("exp.power")} className="flex flex-col gap-3 rounded-lg border p-4">
        <div className="flex flex-col gap-0.5">
          <span className="font-semibold text-body">{t("exp.power")}</span>
          <span className="text-meta text-muted-foreground">{t("exp.power_help")}</span>
        </div>
        <div className="flex flex-wrap items-end gap-2">
          <Field className="w-36">
            <FieldLabel>{t("exp.mde")}</FieldLabel>
            <Input
              type="number"
              min={0.1}
              step={0.5}
              className="text-end tabular-nums"
              value={mde}
              onChange={(e) => setMde(e.target.value)}
            />
          </Field>
          <Button
            variant="outline"
            disabled={!d.primary_metric || !(Number(mde) > 0)}
            loading={power.isPending}
            onClick={() => power.mutate()}
          >
            {t("exp.power_run")}
          </Button>
        </div>
        {power.isError && (
          <p className="text-destructive-foreground text-meta">{errorMessage(power.error)}</p>
        )}
        {power.data && (
          <dl className="grid grid-cols-2 gap-x-4 gap-y-1 text-body sm:grid-cols-3">
            <div>
              <dt className="text-meta text-muted-foreground">{t("exp.n_per_arm")}</dt>
              <dd className="font-semibold tabular-nums">
                {power.data.n_per_arm == null ? "—" : formatNumber(Math.ceil(power.data.n_per_arm))}
              </dd>
            </div>
            <div>
              <dt className="text-meta text-muted-foreground">{t("exp.n_total")}</dt>
              <dd className="font-semibold tabular-nums">
                {power.data.n_total == null ? "—" : formatNumber(Math.ceil(power.data.n_total))}
              </dd>
            </div>
            {power.data.baseline_units != null && power.data.n_total != null && (
              <div>
                <dt className="text-meta text-muted-foreground">{t("exp.power_days")}</dt>
                <dd className="font-semibold tabular-nums">
                  {power.data.baseline_units > 0
                    ? formatNumber(Math.ceil((power.data.n_total / power.data.baseline_units) * 30))
                    : "—"}
                </dd>
              </div>
            )}
          </dl>
        )}
      </section>
    </div>
  );
}
