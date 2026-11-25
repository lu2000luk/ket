// Incremental and guarded rollouts of a flag rule (05 §5.1–5.2): the plans of a flag with their progress, schedule,
// guard checks and halt reason, the pause / resume / advance / check / cancel controls, and the plan editor
// (`flags.set_rollout_plan`, previewed with its dry run).
import { useMutation } from "@tanstack/react-query";
import { Check, Plus, ShieldAlert, Trash2 } from "lucide-react";
import { useState } from "react";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertAction, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { FULL, formatPercent, type Rule, toUnits } from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { Choice } from "./choice";
import { useApprovalSent } from "./use-flag";

export interface Guard {
  metric: string;
  action: "pause" | "rollback";
  max_relative_increase?: number;
  max_relative_decrease?: number;
  max_absolute?: number;
  min_units?: number;
}

export interface RolloutPlan {
  id: string;
  key: string;
  rule_id: string;
  plan: {
    mode: "linear" | "steps";
    from?: number;
    to?: number;
    step?: number;
    every_ms?: number;
    steps?: { at?: string; after_ms?: number; rollout: number }[];
  };
  guards: Guard[];
  status: "active" | "paused" | "halted" | "completed" | "cancelled";
  current_step: number;
  next_at: string | null;
  stepped_at: string | null;
  applied_rollout: number | null;
  halt_reason: {
    reason: string;
    by?: string;
    at?: string;
    comment?: string;
    message?: string;
    action?: string;
  } | null;
  guards_checked_at: string | null;
  guard_results: { metric: string; breached: boolean; reason?: string; error?: string }[] | null;
  schedule: { step: number; rollout: number; applied: boolean; due_at: string | null }[];
}

const STATUS_TONE = {
  active: "info",
  paused: "warning",
  halted: "error",
  completed: "success",
  cancelled: "neutral",
} as const;

/** "Default rule" or "Rule r2 · Beta users" for a plan's rule id. */
export function ruleLabel(ruleId: string, rules: Rule[]): string {
  if (ruleId === "$default") return t("flags.default_rule");
  const i = rules.findIndex((r) => r.id === ruleId);
  const r = rules[i];
  const base = i >= 0 ? t("flags.rule_n", { n: i + 1 }) : ruleId;
  return r?.name ? `${base} · ${r.name}` : base;
}

export const livePlan = (p: RolloutPlan) =>
  p.status === "active" || p.status === "paused" || p.status === "halted";

/** The flag's rollout plans in this env (newest first), shared by the targeting page's markers, banner and panel. */
export function useRolloutPlans(envId: string, flagKey: string) {
  return useOpQuery<{ plans: RolloutPlan[] }>("flags.list_rollout_plans", {
    env_id: envId,
    key: flagKey,
    limit: 50,
  });
}

/** The progress of a plan: a bar to its target, with the applied rollout as a number. */
export function RolloutProgress({ plan, className }: { plan: RolloutPlan; className?: string }) {
  const applied = plan.applied_rollout ?? 0;
  const target = plan.schedule.at(-1)?.rollout ?? plan.plan.to ?? FULL;
  return (
    <div className={cn("flex min-w-0 items-center gap-2", className)}>
      <div
        role="progressbar"
        aria-label={t("flags.rollout_progress")}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={applied / 1000}
        aria-valuetext={formatPercent(applied)}
        className="relative h-1.5 min-w-16 flex-1 overflow-hidden rounded-full bg-muted"
      >
        <div
          className="absolute inset-y-0 start-0 rounded-full bg-gray-300 dark:bg-gray-500"
          style={{ width: `${(target / FULL) * 100}%` }}
        />
        <div
          className={cn(
            "absolute inset-y-0 start-0 rounded-full",
            plan.status === "halted" ? "bg-destructive" : "bg-brand",
          )}
          style={{ width: `${(applied / FULL) * 100}%` }}
        />
      </div>
      <span className="shrink-0 text-meta tabular-nums">
        {formatPercent(applied)}
        <span className="text-muted-foreground"> / {formatPercent(target)}</span>
      </span>
    </div>
  );
}

/** A guard halt or a halted plan at the top of the targeting page, with Resume. */
export function HaltBanner({
  plans,
  rules,
  envId,
  canWrite,
}: {
  plans: RolloutPlan[];
  rules: Rule[];
  envId: string;
  canWrite: boolean;
}) {
  const sent = useApprovalSent();
  const resume = useOpMutation("flags.resume_rollout", {
    onSuccess: () => toast.success(t("flags.rollout_resumed")),
    onError: (e) => sent(e) || toast.error(e),
  });
  const halted = plans.filter((p) => p.status === "halted");
  if (halted.length === 0) return null;
  return (
    <>
      {halted.map((p) => (
        <Alert key={p.id} variant="error">
          <ShieldAlert aria-hidden />
          <AlertTitle>
            {t("flags.rollout_halted_title", { rule: ruleLabel(p.rule_id, rules) })}
          </AlertTitle>
          <AlertDescription>
            {haltText(p)}
            {p.halt_reason?.at && ` · ${formatDateTime(p.halt_reason.at)}`}
          </AlertDescription>
          {canWrite && (
            <AlertAction>
              <Button
                size="sm"
                variant="outline"
                loading={resume.isPending}
                onClick={() => resume.mutate({ env_id: envId, key: p.key, rule_id: p.rule_id })}
              >
                {t("flags.rollout_resume")}
              </Button>
            </AlertAction>
          )}
        </Alert>
      ))}
    </>
  );
}

function haltText(p: RolloutPlan): string {
  const h = p.halt_reason;
  if (!h) return "";
  const breached = (p.guard_results ?? []).filter((g) => g.breached).map((g) => g.metric);
  if (h.reason === "guard")
    return t("flags.halt_guard", {
      metrics: breached.join(", ") || "—",
      action: h.action === "rollback" ? t("flags.guard_rollback") : t("flags.guard_pause"),
    });
  const known = ["manual", "manual_override", "rule_missing", "kill_switch", "error", "cancelled"];
  const text = known.includes(h.reason) ? t(`flags.halt_${h.reason}` as MessageKey) : h.reason;
  return h.comment || h.message ? `${text}: ${h.comment ?? h.message}` : text;
}

/** One plan in the sidebar: rule, status, progress, next step, guards and its controls. */
export function PlanItem({
  plan: p,
  rules,
  envId,
  canWrite,
}: {
  plan: RolloutPlan;
  rules: Rule[];
  envId: string;
  canWrite: boolean;
}) {
  const ref = { env_id: envId, key: p.key, rule_id: p.rule_id };
  const sent = useApprovalSent();
  const opts = (done: MessageKey) => ({
    onSuccess: () => toast.success(t(done)),
    onError: (e: Error) => sent(e) || toast.error(e),
  });
  const pause = useOpMutation("flags.pause_rollout", opts("flags.rollout_paused"));
  const resume = useOpMutation("flags.resume_rollout", opts("flags.rollout_resumed"));
  const advance = useOpMutation("flags.advance_rollout", opts("flags.rollout_advanced"));
  const check = useOpMutation("flags.check_rollout_guards", opts("flags.guards_checked"));
  const cancel = useOpMutation("flags.cancel_rollout", opts("flags.rollout_cancelled"));
  // cancelling drops the plan's progress and guards: not undoable, so it asks first
  const [confirmCancel, setConfirmCancel] = useState(false);
  const label = ruleLabel(p.rule_id, rules);
  const live = livePlan(p);
  const steps = p.schedule.length;
  const breached = (p.guard_results ?? []).filter((g) => g.breached).length;

  return (
    <li className="flex min-w-0 flex-col gap-2 p-3">
      <div className="flex min-w-0 items-center gap-2">
        <span className="min-w-0 flex-1 truncate font-medium text-body" title={label}>
          {label}
        </span>
        <StatusBadge
          tone={STATUS_TONE[p.status]}
          label={t(`flags.plan_${p.status}` as MessageKey)}
        />
      </div>
      <RolloutProgress plan={p} />
      <p className="text-meta text-muted-foreground">
        {t("flags.plan_step", { n: Math.min(p.current_step, steps), of: steps })}
        {p.status === "active" && p.next_at && (
          <>
            {" · "}
            <time dateTime={p.next_at} title={formatDateTime(p.next_at)}>
              {t("flags.plan_next", { when: formatAgo(p.next_at) })}
            </time>
          </>
        )}
      </p>
      {p.guards.length > 0 && (
        <p
          className={cn(
            "text-meta",
            breached ? "text-destructive-foreground" : "text-muted-foreground",
          )}
        >
          {t("flags.plan_guards", { n: p.guards.length })}
          {p.guards_checked_at &&
            ` · ${t("flags.plan_checked", { when: formatAgo(p.guards_checked_at) })}`}
          {breached > 0 && ` · ${t("flags.plan_breached", { n: breached })}`}
        </p>
      )}
      <details className="group text-meta">
        <summary className="cursor-pointer select-none rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring">
          {t("flags.plan_schedule")}
        </summary>
        <ol
          className="mt-2 flex flex-col gap-1"
          aria-label={t("flags.plan_schedule_of", { label })}
        >
          {p.schedule.map((s) => (
            <li key={s.step} className="flex items-center gap-2 tabular-nums">
              {s.applied ? (
                <Check aria-label={t("flags.plan_applied")} className="size-3.5 text-success" />
              ) : (
                <span aria-hidden className="size-3.5 rounded-full border" />
              )}
              <span className="w-16">{formatPercent(s.rollout)}</span>
              <span className="truncate text-muted-foreground">
                {s.due_at ? formatDateTime(s.due_at) : t("flags.plan_at_start")}
              </span>
            </li>
          ))}
        </ol>
      </details>
      {canWrite && live && (
        <div className="flex flex-wrap gap-1">
          {p.status === "active" ? (
            <Button
              size="xs"
              variant="outline"
              aria-label={t("flags.rollout_pause_of", { label })}
              loading={pause.isPending}
              onClick={() => pause.mutate(ref)}
            >
              {t("flags.rollout_pause")}
            </Button>
          ) : (
            <Button
              size="xs"
              variant="outline"
              aria-label={t("flags.rollout_resume_of", { label })}
              loading={resume.isPending}
              onClick={() => resume.mutate(ref)}
            >
              {t("flags.rollout_resume")}
            </Button>
          )}
          <Button
            size="xs"
            variant="ghost"
            loading={advance.isPending}
            onClick={() => advance.mutate(ref)}
          >
            {t("flags.rollout_advance")}
          </Button>
          {p.guards.length > 0 && (
            <Button
              size="xs"
              variant="ghost"
              loading={check.isPending}
              onClick={() => check.mutate(ref)}
            >
              {t("flags.rollout_check")}
            </Button>
          )}
          <Button
            size="xs"
            variant="ghost"
            className="ms-auto text-destructive-foreground"
            aria-label={t("flags.rollout_cancel_of", { label })}
            loading={cancel.isPending}
            onClick={() => setConfirmCancel(true)}
          >
            {t("flags.rollout_cancel")}
          </Button>
        </div>
      )}
      <ConfirmDialog
        open={confirmCancel}
        title={t("flags.rollout_cancel_of", { label })}
        body={t("flags.rollout_cancel_body")}
        action={t("flags.rollout_cancel_confirm")}
        onClose={() => setConfirmCancel(false)}
        onConfirm={() => {
          setConfirmCancel(false);
          cancel.mutate(ref);
        }}
      />
    </li>
  );
}

interface StepRow {
  hours: string;
  percent: string;
}
interface GuardRow {
  id: number;
  metric: string;
  action: "pause" | "rollback";
  kind: "max_relative_increase" | "max_relative_decrease";
  percent: string;
}

const HOUR = 3_600_000;
const num = (s: string) => (s.trim() === "" ? Number.NaN : Number(s));
const pct = (s: string) => {
  const n = num(s);
  return Number.isFinite(n) && n >= 0 && n <= 100;
};

/** The plan editor: rule, linear or step mode, business hours and guards; previewed with the dry run. */
export function RolloutDialog({
  open,
  onOpenChange,
  envId,
  projectId,
  timeZone,
  flagKey,
  rules,
  initialRule = "$default",
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  envId: string;
  projectId: string;
  timeZone: string;
  flagKey: string;
  rules: Rule[];
  initialRule?: string;
}) {
  const api = useApi();
  const [rule, setRule] = useState(initialRule);
  const [mode, setMode] = useState<"linear" | "steps">("linear");
  const [from, setFrom] = useState("5");
  const [to, setTo] = useState("100");
  const [step, setStep] = useState("10");
  const [every, setEvery] = useState("24");
  const [steps, setSteps] = useState<StepRow[]>([
    { hours: "0", percent: "1" },
    { hours: "24", percent: "10" },
    { hours: "48", percent: "50" },
    { hours: "72", percent: "100" },
  ]);
  const [business, setBusiness] = useState(false);
  const [guards, setGuards] = useState<GuardRow[]>([]);
  const metrics = useOpQuery<{ metrics: { key: string; name: string }[] }>(
    "metrics.list",
    { project_id: projectId, limit: 200 },
    { enabled: open },
  );

  // hours are since the start: a step earlier than the one before would give a negative after_ms
  const outOfOrder = (i: number) => i > 0 && num(steps[i].hours) < num(steps[i - 1].hours);
  const valid =
    mode === "linear"
      ? [from, to, step].every(pct) && num(step) > 0 && num(every) >= 1 / 60
      : steps.length > 0 &&
        steps.every((s, i) => pct(s.percent) && num(s.hours) >= 0 && !outOfOrder(i));
  const guardsOk = guards.every((g) => g.metric !== "" && pct(g.percent) && num(g.percent) > 0);

  function input(dryRun: boolean) {
    const plan =
      mode === "linear"
        ? {
            mode,
            from: toUnits(num(from)),
            to: toUnits(num(to)),
            step: toUnits(num(step)),
            every_ms: Math.max(60_000, Math.round(num(every) * HOUR)),
          }
        : {
            mode,
            steps: steps.map((s, i) => ({
              after_ms: Math.round((num(s.hours) - (i === 0 ? 0 : num(steps[i - 1].hours))) * HOUR),
              rollout: toUnits(num(s.percent)),
            })),
          };
    return {
      env_id: envId,
      key: flagKey,
      rule_id: rule,
      plan: {
        ...plan,
        ...(business
          ? { business_hours: { tz: timeZone, days: [1, 2, 3, 4, 5], from: "09:00", to: "17:00" } }
          : {}),
      },
      ...(guards.length
        ? {
            guards: guards.map((g) => ({
              metric: g.metric,
              action: g.action,
              [g.kind]: num(g.percent) / 100,
            })),
          }
        : {}),
      ...(dryRun ? { dry_run: true } : {}),
    };
  }

  // a dry run stores nothing: a plain mutation, no cache invalidation
  const preview = useMutation({
    mutationFn: () => api.op<RolloutPlan>("flags.set_rollout_plan", input(true)),
  });
  const sent = useApprovalSent();
  const save = useOpMutation<RolloutPlan>("flags.set_rollout_plan", {
    onSuccess: () => {
      toast.success(t("flags.rollout_saved"));
      onOpenChange(false);
    },
    onError: (e) =>
      sent(e, () => {
        save.reset();
        onOpenChange(false);
      }),
  });
  const options: [string, string][] = [
    ["$default", t("flags.default_rule")],
    ...rules
      .filter((r) => r.id)
      .map((r): [string, string] => [r.id as string, ruleLabel(r.id as string, rules)]),
  ];

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("flags.rollout_new")}</DialogTitle>
          <DialogDescription>{t("flags.rollout_new_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-5">
          <Field>
            <FieldLabel>{t("flags.rollout_rule")}</FieldLabel>
            <Choice
              label={t("flags.rollout_rule")}
              value={rule}
              options={options}
              onChange={setRule}
            />
            <FieldDescription>{t("flags.rollout_rule_help")}</FieldDescription>
          </Field>
          <RadioGroup
            aria-label={t("flags.rollout_mode")}
            className="flex flex-row gap-4"
            value={mode}
            onValueChange={(m) => setMode(m as "linear" | "steps")}
          >
            <Label className="flex items-center gap-2">
              <Radio value="linear" />
              {t("flags.rollout_linear")}
            </Label>
            <Label className="flex items-center gap-2">
              <Radio value="steps" />
              {t("flags.rollout_steps")}
            </Label>
          </RadioGroup>
          {mode === "linear" ? (
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
              {(
                [
                  ["flags.rollout_from", from, setFrom],
                  ["flags.rollout_to", to, setTo],
                  ["flags.rollout_step", step, setStep],
                  ["flags.rollout_every", every, setEvery],
                ] as const
              ).map(([label, v, set]) => (
                <Field key={label}>
                  <FieldLabel>{t(label)}</FieldLabel>
                  <Input
                    type="number"
                    min={0}
                    step="any"
                    className="text-end tabular-nums"
                    value={v}
                    onChange={(e) => set(e.target.value)}
                  />
                </Field>
              ))}
            </div>
          ) : (
            <div className="flex flex-col gap-2">
              <div className="grid grid-cols-[1fr_1fr_2rem] gap-2 text-micro text-muted-foreground uppercase">
                <span>{t("flags.rollout_after_hours")}</span>
                <span>{t("flags.rollout")}</span>
              </div>
              {steps.map((s, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: steps are positional
                <div key={i} className="grid grid-cols-[1fr_1fr_2rem] items-center gap-2">
                  <Input
                    type="number"
                    min={0}
                    aria-label={t("flags.rollout_step_hours", { n: i + 1 })}
                    aria-invalid={outOfOrder(i) || undefined}
                    className="text-end tabular-nums"
                    value={s.hours}
                    onChange={(e) =>
                      setSteps((xs) =>
                        xs.map((x, j) => (j === i ? { ...x, hours: e.target.value } : x)),
                      )
                    }
                  />
                  <Input
                    type="number"
                    min={0}
                    max={100}
                    aria-label={t("flags.rollout_step_percent", { n: i + 1 })}
                    className="text-end tabular-nums"
                    value={s.percent}
                    onChange={(e) =>
                      setSteps((xs) =>
                        xs.map((x, j) => (j === i ? { ...x, percent: e.target.value } : x)),
                      )
                    }
                  />
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.rollout_step_remove", { n: i + 1 })}
                    disabled={steps.length <= 1}
                    onClick={() => setSteps((xs) => xs.filter((_, j) => j !== i))}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </div>
              ))}
              {steps.some((_, i) => outOfOrder(i)) && (
                <p role="alert" className="text-destructive-foreground text-sm">
                  {t("flags.rollout_hours_order")}
                </p>
              )}
              <div>
                <Button
                  size="sm"
                  variant="outline"
                  disabled={steps.length >= 50}
                  onClick={() =>
                    setSteps((xs) => [
                      ...xs,
                      { hours: String(num(xs.at(-1)?.hours ?? "0") + 24), percent: "100" },
                    ])
                  }
                >
                  <Plus aria-hidden />
                  {t("flags.rollout_add_step")}
                </Button>
              </div>
            </div>
          )}
          <Label className="flex items-start gap-3">
            <Switch checked={business} onCheckedChange={setBusiness} />
            <span className="flex flex-col">
              <span>{t("flags.rollout_business")}</span>
              <span className="text-meta text-muted-foreground">
                {t("flags.rollout_business_help", { tz: timeZone })}
              </span>
            </span>
          </Label>
          <div className="flex flex-col gap-2">
            <div className="flex flex-col gap-0.5">
              <span className="font-semibold text-body">{t("flags.guards")}</span>
              <span className="text-meta text-muted-foreground">{t("flags.guards_help")}</span>
            </div>
            {guards.map((g, i) => {
              const set = (patch: Partial<GuardRow>) =>
                setGuards((xs) => xs.map((x, j) => (j === i ? { ...x, ...patch } : x)));
              return (
                <div
                  key={g.id}
                  className="grid grid-cols-1 gap-2 rounded-lg border p-2 sm:grid-cols-[1fr_8rem_10rem_5rem_2rem]"
                >
                  <Choice
                    label={t("flags.guard_metric_n", { n: i + 1 })}
                    value={g.metric || null}
                    options={[
                      ["$crash_rate", t("flags.guard_crash_rate")],
                      ["$ai_error_rate", t("flags.guard_ai_error_rate")],
                      ...(metrics.data?.metrics ?? []).map((m): [string, string] => [
                        m.key,
                        m.name,
                      ]),
                    ]}
                    onChange={(metric) => set({ metric })}
                  />
                  <Choice
                    label={t("flags.guard_action_n", { n: i + 1 })}
                    value={g.action}
                    options={[
                      ["pause", t("flags.guard_pause")],
                      ["rollback", t("flags.guard_rollback")],
                    ]}
                    onChange={(action) => set({ action })}
                  />
                  <Choice
                    label={t("flags.guard_kind_n", { n: i + 1 })}
                    value={g.kind}
                    options={[
                      ["max_relative_increase", t("flags.guard_increase")],
                      ["max_relative_decrease", t("flags.guard_decrease")],
                    ]}
                    onChange={(kind) => set({ kind })}
                  />
                  <Input
                    type="number"
                    min={0}
                    aria-label={t("flags.guard_percent_n", { n: i + 1 })}
                    className="text-end tabular-nums"
                    value={g.percent}
                    onChange={(e) => set({ percent: e.target.value })}
                  />
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.guard_remove_n", { n: i + 1 })}
                    onClick={() => setGuards((xs) => xs.filter((_, j) => j !== i))}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </div>
              );
            })}
            <div>
              <Button
                size="sm"
                variant="outline"
                disabled={guards.length >= 10}
                onClick={() =>
                  setGuards((xs) => [
                    ...xs,
                    {
                      id: (xs.at(-1)?.id ?? 0) + 1,
                      metric: "",
                      action: "pause",
                      kind: "max_relative_increase",
                      percent: "10",
                    },
                  ])
                }
              >
                <Plus aria-hidden />
                {t("flags.guard_add")}
              </Button>
            </div>
          </div>
          {preview.data && (
            <section
              aria-label={t("flags.plan_schedule")}
              className="flex flex-col gap-1 rounded-lg border p-3"
            >
              <span className="font-semibold text-body">{t("flags.plan_schedule")}</span>
              <ol className="flex flex-col gap-0.5 text-meta tabular-nums">
                {preview.data.schedule.map((s) => (
                  <li key={s.step} className="flex gap-3">
                    <span className="w-16">{formatPercent(s.rollout)}</span>
                    <span className="text-muted-foreground">
                      {s.due_at ? formatDateTime(s.due_at) : t("flags.plan_at_start")}
                    </span>
                  </li>
                ))}
              </ol>
            </section>
          )}
          {(preview.isError || save.isError) && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {errorMessage(save.error ?? preview.error)}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
          <Button
            variant="outline"
            disabled={!valid || !guardsOk}
            loading={preview.isPending}
            onClick={() => preview.mutate()}
          >
            {t("flags.rollout_preview")}
          </Button>
          <Button
            disabled={!valid || !guardsOk}
            loading={save.isPending}
            onClick={() => save.mutate(input(false))}
          >
            {t("flags.rollout_start")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
