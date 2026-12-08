// The journey builder's settings side sheet (05 §11.9): docked beside the canvas, it edits the selected node (every
// built-in type: waits, branch cases as KEX, split arms, send with the template picker and a preview, in-app,
// actions, offers; custom script nodes through their schema-generated form with binding chips) or, for the trigger
// card, the journey's trigger, entry rules, exit events, goal and error handling. Edits apply to the canvas at once;
// typing in one field is one undo step. `journeys.validate` messages show under the fields they concern.
import { Link } from "@tanstack/react-router";
import { Plus, Trash2, X } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { KexInput } from "@/components/flags/kex-input";
import {
  bindingVariables,
  CustomNodeForm,
  type CustomNodeType,
} from "@/components/journeys/custom-node-form";
import { TypeIcon, typeName } from "@/components/journeys/palette";
import { MessagePreview } from "@/components/marketing/message-preview";
import { CohortPicker, F, TemplatePicker, useScope } from "@/components/marketing/shared";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import {
  ACTIONS,
  customDef,
  fieldErrors,
  type Issue,
  type JNode,
  type JourneyGraph,
  type NodeTypeDef,
  TRIGGERS,
} from "@/lib/journeys";
import type { Preview } from "@/lib/marketing";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

export interface SheetProps {
  id: string;
  graph: JourneyGraph;
  defs: NodeTypeDef[];
  kind: "triggered" | "broadcast";
  issues: Issue[];
  readOnly?: boolean;
  /** `key` groups typing in one field into one undo step */
  onChange: (next: JourneyGraph, key: string) => void;
  onClose: () => void;
}

const SPLIT_TOTAL = 100_000;

export function NodeSheet(p: SheetProps) {
  const trigger = p.id === "$trigger";
  const n = trigger ? null : p.graph.nodes[p.id];
  if (!trigger && !n) return null;
  const def = n ? customDef(n, p.defs) : undefined;
  const title = trigger ? t("journeys.trigger") : typeName(n?.type ?? "", p.defs, n?.node);
  const errs = fieldErrors(p.issues);
  const setNode = (patch: Partial<JNode>, key: string) =>
    n &&
    p.onChange(
      { ...p.graph, nodes: { ...p.graph.nodes, [p.id]: { ...n, ...patch } } },
      `${p.id}.${key}`,
    );
  const setGraph = (patch: Partial<JourneyGraph>, key: string) =>
    p.onChange({ ...p.graph, ...patch }, `$journey.${key}`);
  return (
    <aside
      aria-label={t("journeys.settings_of", { name: title })}
      className="flex h-full w-full min-w-0 flex-col border-s bg-background"
    >
      <header className="flex h-12 shrink-0 items-center gap-2 border-b px-4">
        {trigger ? null : <TypeIcon type={n?.type ?? ""} def={def} />}
        <h2 className="min-w-0 flex-1 truncate font-medium text-body">{title}</h2>
        {!trigger && <span className="font-mono text-meta text-muted-foreground">{p.id}</span>}
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={t("common.close")}
          shortcut="Esc"
          onClick={p.onClose}
        >
          <X />
        </Button>
      </header>
      <fieldset
        disabled={p.readOnly}
        className="flex min-h-0 flex-1 flex-col gap-4 overflow-y-auto overscroll-contain p-4"
      >
        {trigger ? (
          <TriggerForm graph={p.graph} kind={p.kind} errors={errs} set={setGraph} />
        ) : n?.type === "custom" ? (
          <CustomForm
            id={p.id}
            n={n}
            def={def}
            graph={p.graph}
            defs={p.defs}
            issues={p.issues}
            set={setNode}
          />
        ) : (
          n && <BuiltinForm n={n} errors={errs} set={setNode} />
        )}
        {p.issues.some((i) => !inline(i.field)) && (
          <ul className="flex flex-col gap-1 text-body text-destructive-foreground">
            {p.issues
              .filter((i) => !inline(i.field))
              .map((i, k) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: issues are positional
                <li key={k}>
                  {i.field && <span className="font-mono text-meta">{i.field}: </span>}
                  {i.message}
                </li>
              ))}
          </ul>
        )}
      </fieldset>
    </aside>
  );
}

// fields whose messages the forms show under the control itself
const INLINE = new Set(
  "trigger trigger.event trigger.cohort entry.reentry entry.max_concurrent_per_user exit_on goal goal.within_ms on_error duration_ms event timeout_ms cases arms channel template topic connection message survey ttl_ms offer action key flag variant data".split(
    " ",
  ),
);
const inline = (field: string) =>
  INLINE.has(field) || /^cases\.\d+\.if$/.test(field) || field.startsWith("settings.");

// --- shared controls -----------------------------------------------------------------------------------------------

const UNITS: [number, string][] = [
  [1000, "s"],
  [60_000, "min"],
  [3_600_000, "h"],
  [86_400_000, "d"],
];

/** A duration in ms as a number and a unit (the largest unit that divides it). */
function DurationInput({
  label,
  value,
  onChange,
  error,
  optional,
}: {
  label: string;
  value: unknown;
  onChange: (ms: number | undefined) => void;
  error?: string;
  optional?: boolean;
}) {
  const ms = typeof value === "number" ? value : undefined;
  const [unit, setUnit] = useState(
    () => [...UNITS].reverse().find(([u]) => ms !== undefined && ms % u === 0)?.[0] ?? 3_600_000,
  );
  const n = ms === undefined ? "" : String(ms / unit);
  return (
    <F label={optional ? `${label} ${t("journeys.optional")}` : label} hint={error}>
      <div className="flex gap-2">
        <Input
          aria-label={label}
          type="number"
          min={0}
          className="w-28 tabular-nums"
          value={n}
          aria-invalid={!!error || undefined}
          onChange={(e) => {
            const v = e.target.value;
            onChange(v === "" ? undefined : Math.round(Number(v) * unit));
          }}
        />
        <Choice
          label={t("journeys.unit")}
          value={String(unit)}
          onChange={(u) => {
            setUnit(Number(u));
            if (ms !== undefined) onChange(Math.round((ms / unit) * Number(u)));
          }}
          options={UNITS.map(([u, s]) => ({
            value: String(u),
            label: t(`journeys.unit_${s}` as MessageKey),
          }))}
        />
      </div>
    </F>
  );
}

function Text({
  label,
  value,
  onChange,
  error,
  mono,
  placeholder,
  optional,
}: {
  label: string;
  value: unknown;
  onChange: (v: string | undefined) => void;
  error?: string;
  mono?: boolean;
  placeholder?: string;
  optional?: boolean;
}) {
  return (
    <F label={optional ? `${label} ${t("journeys.optional")}` : label} hint={error}>
      <Input
        value={typeof value === "string" ? value : ""}
        placeholder={placeholder}
        className={cn(mono && "font-mono")}
        aria-invalid={!!error || undefined}
        onChange={(e) => onChange(e.target.value === "" && optional ? undefined : e.target.value)}
      />
    </F>
  );
}

/** A JSON value edited as text, applied when it parses. */
function Json({
  label,
  value,
  onChange,
  error,
}: {
  label: string;
  value: unknown;
  onChange: (v: unknown) => void;
  error?: string;
}) {
  const [text, setText] = useState(() =>
    value === undefined ? "" : JSON.stringify(value, null, 2),
  );
  const [bad, setBad] = useState(false);
  return (
    <F label={label} hint={bad ? t("journeys.json_invalid") : error}>
      <Textarea
        value={text}
        rows={3}
        className="font-mono text-mono"
        aria-invalid={bad || !!error || undefined}
        onChange={(e) => {
          setText(e.target.value);
          if (e.target.value.trim() === "") {
            setBad(false);
            onChange(undefined);
            return;
          }
          try {
            onChange(JSON.parse(e.target.value));
            setBad(false);
          } catch {
            setBad(true);
          }
        }}
      />
    </F>
  );
}

// --- trigger -------------------------------------------------------------------------------------------------------

function TriggerForm({
  graph: g,
  kind,
  errors,
  set,
}: {
  graph: JourneyGraph;
  kind: "triggered" | "broadcast";
  errors: Record<string, string>;
  set: (patch: Partial<JourneyGraph>, key: string) => void;
}) {
  const { project } = useScope();
  const tr = (g.trigger ?? { type: "api" }) as Record<string, unknown>;
  const entry = (g.entry ?? {}) as Record<string, unknown>;
  const setTr = (patch: Record<string, unknown>, key: string) =>
    set({ trigger: { ...tr, ...patch } }, `trigger.${key}`);
  const setEntry = (patch: Record<string, unknown>, key: string) =>
    set({ entry: { ...entry, ...patch } }, `entry.${key}`);
  const reentry = entry.reentry;
  const reentryMode =
    typeof reentry === "object" && reentry !== null ? "cooldown" : String(reentry ?? "never");
  const types = TRIGGERS.filter((x) =>
    kind === "broadcast" ? x === "broadcast" : x !== "broadcast",
  );
  return (
    <>
      <F label={t("journeys.trigger_type")} hint={errors.trigger}>
        <Choice
          label={t("journeys.trigger_type")}
          className="w-full"
          value={String(tr.type ?? "api")}
          onChange={(v) => set({ trigger: { type: v } }, "trigger.type")}
          options={types.map((x) => ({
            value: x,
            label: t(`journeys.trigger_${x}` as MessageKey),
          }))}
        />
      </F>
      {tr.type === "event" && (
        <>
          <Text
            label={t("journeys.event")}
            mono
            value={tr.event}
            error={errors["trigger.event"]}
            placeholder="signup_completed"
            onChange={(v) => setTr({ event: v }, "event")}
          />
          <KexInput
            projectId={project.id}
            label={t("journeys.where")}
            value={String(tr.where ?? "")}
            onChange={(v) => setTr({ where: v || undefined }, "where")}
          />
        </>
      )}
      {(tr.type === "cohort_entered" || tr.type === "cohort_exited" || tr.type === "broadcast") && (
        <F label={t("journeys.cohort")} hint={errors["trigger.cohort"]}>
          <CohortPicker
            value={(tr.cohort as string) ?? null}
            onChange={(v) => setTr({ cohort: v ?? undefined }, "cohort")}
          />
        </F>
      )}
      <F label={t("journeys.reentry")} hint={errors["entry.reentry"]}>
        <Choice
          label={t("journeys.reentry")}
          className="w-full"
          value={reentryMode}
          onChange={(v) =>
            setEntry({ reentry: v === "cooldown" ? { cooldown_ms: 7 * 86_400_000 } : v }, "reentry")
          }
          options={["never", "after_exit", "cooldown"].map((x) => ({
            value: x,
            label: t(`journeys.reentry_${x}` as MessageKey),
          }))}
        />
      </F>
      {reentryMode === "cooldown" && (
        <DurationInput
          label={t("journeys.cooldown")}
          value={(reentry as { cooldown_ms?: number }).cooldown_ms}
          onChange={(ms) => setEntry({ reentry: { cooldown_ms: ms ?? 0 } }, "cooldown")}
        />
      )}
      <F label={t("journeys.max_concurrent")} hint={errors["entry.max_concurrent_per_user"]}>
        <Input
          type="number"
          min={1}
          max={10}
          className="w-28 tabular-nums"
          value={String(entry.max_concurrent_per_user ?? 1)}
          onChange={(e) =>
            setEntry({ max_concurrent_per_user: Number(e.target.value) || 1 }, "max")
          }
        />
      </F>
      <KexInput
        projectId={project.id}
        label={t("journeys.audience")}
        value={String(entry.audience ?? "")}
        onChange={(v) => setEntry({ audience: v || undefined }, "audience")}
      />
      {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
      <label className="flex items-center gap-2 text-body">
        <Switch
          checked={entry.consent_purpose === "marketing"}
          onCheckedChange={(on) =>
            setEntry({ consent_purpose: on ? "marketing" : undefined }, "consent")
          }
        />
        {t("journeys.marketing_consent")}
      </label>
      <Text
        label={t("journeys.exit_on")}
        mono
        optional
        value={(g.exit_on ?? []).map((x) => x.event).join(", ")}
        error={errors.exit_on}
        placeholder="subscription_started"
        onChange={(v) =>
          set(
            {
              exit_on: (v ?? "")
                .split(",")
                .map((s) => s.trim())
                .filter(Boolean)
                .map((event) => ({ event })),
            },
            "exit_on",
          )
        }
      />
      <Text
        label={t("journeys.goal")}
        mono
        optional
        value={g.goal?.event}
        error={errors.goal ?? errors["goal.within_ms"]}
        placeholder="purchase_completed"
        onChange={(v) => set({ goal: v ? { ...(g.goal ?? {}), event: v } : null }, "goal")}
      />
      {g.goal?.event && (
        <>
          <DurationInput
            label={t("journeys.goal_within")}
            optional
            value={g.goal.within_ms ?? undefined}
            onChange={(ms) =>
              set({ goal: { ...(g.goal ?? { event: "" }), within_ms: ms ?? null } }, "goal_within")
            }
          />
          {/* biome-ignore lint/a11y/noLabelWithoutControl: the Switch renders the control inside the label */}
          <label className="flex items-center gap-2 text-body">
            <Switch
              checked={g.goal.exit === true}
              onCheckedChange={(on) =>
                set({ goal: { ...(g.goal ?? { event: "" }), exit: on } }, "goal_exit")
              }
            />
            {t("journeys.goal_exit")}
          </label>
        </>
      )}
      <F label={t("journeys.on_error")} hint={errors.on_error}>
        <Choice
          label={t("journeys.on_error")}
          className="w-full"
          value={g.on_error ?? "fail"}
          onChange={(v) => set({ on_error: v as "fail" | "exit" }, "on_error")}
          options={["fail", "exit"].map((x) => ({
            value: x,
            label: t(`journeys.on_error_${x}` as MessageKey),
          }))}
        />
      </F>
    </>
  );
}

// --- built-in nodes ------------------------------------------------------------------------------------------------

function BuiltinForm({
  n,
  errors,
  set,
}: {
  n: JNode;
  errors: Record<string, string>;
  set: (patch: Partial<JNode>, key: string) => void;
}) {
  const { project } = useScope();
  switch (n.type) {
    case "wait": {
      const mode = n.until_local_time !== undefined ? "until" : "duration";
      return (
        <>
          <F label={t("journeys.wait_mode")}>
            <Choice
              label={t("journeys.wait_mode")}
              className="w-full"
              value={mode}
              onChange={(v) =>
                set(
                  v === "until"
                    ? { until_local_time: "10:00", duration_ms: undefined }
                    : { duration_ms: 86_400_000, until_local_time: undefined },
                  "mode",
                )
              }
              options={[
                { value: "duration", label: t("journeys.wait_duration") },
                { value: "until", label: t("journeys.wait_until_time") },
              ]}
            />
          </F>
          {mode === "duration" ? (
            <DurationInput
              label={t("journeys.duration")}
              value={n.duration_ms}
              error={errors.duration_ms}
              onChange={(ms) => set({ duration_ms: ms }, "duration_ms")}
            />
          ) : (
            <F
              label={t("journeys.local_time")}
              hint={errors.duration_ms ?? t("journeys.local_time_hint")}
            >
              <Input
                type="time"
                className="w-32"
                value={String(n.until_local_time ?? "")}
                onChange={(e) => set({ until_local_time: e.target.value }, "until_local_time")}
              />
            </F>
          )}
        </>
      );
    }
    case "wait_until":
      return (
        <>
          <Text
            label={t("journeys.event")}
            mono
            value={n.event}
            error={errors.event}
            placeholder="trial_started"
            onChange={(v) => set({ event: v }, "event")}
          />
          <DurationInput
            label={t("journeys.timeout")}
            value={n.timeout_ms}
            error={errors.timeout_ms}
            onChange={(ms) => set({ timeout_ms: ms }, "timeout_ms")}
          />
        </>
      );
    case "branch": {
      const cases = (Array.isArray(n.cases) ? n.cases : []) as {
        if?: string;
        next?: string | null;
      }[];
      const put = (list: typeof cases, key: string) => set({ cases: list }, key);
      return (
        <>
          {cases.map((c, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: cases are positional (the port ids are their indexes)
            <div key={i} className="flex items-start gap-2">
              <div className="min-w-0 flex-1">
                <KexInput
                  projectId={project.id}
                  label={t("journeys.case_n", { n: i + 1 })}
                  value={c.if ?? ""}
                  onChange={(v) =>
                    put(
                      cases.map((x, j) => (j === i ? { ...x, if: v } : x)),
                      `case.${i}`,
                    )
                  }
                />
                {errors[`cases.${i}.if`] && (
                  <p className="mt-1 text-meta text-destructive-foreground">
                    {errors[`cases.${i}.if`]}
                  </p>
                )}
              </div>
              <Button
                size="icon-sm"
                variant="ghost"
                className="mt-6"
                aria-label={t("journeys.remove_case", { n: i + 1 })}
                disabled={cases.length <= 1}
                onClick={() =>
                  put(
                    cases.filter((_, j) => j !== i),
                    "cases",
                  )
                }
              >
                <Trash2 />
              </Button>
            </div>
          ))}
          {errors.cases && <p className="text-meta text-destructive-foreground">{errors.cases}</p>}
          <Button
            variant="outline"
            size="sm"
            className="self-start"
            disabled={cases.length >= 20}
            onClick={() => put([...cases, { if: "", next: null }], "cases")}
          >
            <Plus aria-hidden />
            {t("journeys.add_case")}
          </Button>
        </>
      );
    }
    case "split": {
      const arms = (Array.isArray(n.arms) ? n.arms : []) as {
        key?: string;
        weight?: number;
        next?: string | null;
      }[];
      const total = arms.reduce((a, x) => a + (x.weight ?? 0), 0);
      const put = (list: typeof arms, key: string) => set({ arms: list }, key);
      return (
        <>
          {arms.map((a, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: arms are positional (the port ids are their indexes)
            <div key={i} className="flex items-end gap-2">
              <F label={t("journeys.arm_key")}>
                <Input
                  className="w-28 font-mono"
                  value={a.key ?? ""}
                  onChange={(e) =>
                    put(
                      arms.map((x, j) => (j === i ? { ...x, key: e.target.value } : x)),
                      `arm.${i}.key`,
                    )
                  }
                />
              </F>
              <F label={t("journeys.arm_weight")}>
                <Input
                  type="number"
                  min={0}
                  max={100}
                  step="0.1"
                  className="w-24 tabular-nums"
                  value={String(((a.weight ?? 0) / SPLIT_TOTAL) * 100)}
                  onChange={(e) =>
                    put(
                      arms.map((x, j) =>
                        j === i
                          ? {
                              ...x,
                              weight: Math.round((Number(e.target.value) / 100) * SPLIT_TOTAL),
                            }
                          : x,
                      ),
                      `arm.${i}.weight`,
                    )
                  }
                />
              </F>
              <Button
                size="icon-sm"
                variant="ghost"
                className="mb-1"
                aria-label={t("journeys.remove_arm", { key: a.key ?? String(i + 1) })}
                disabled={arms.length <= 2}
                onClick={() =>
                  put(
                    arms.filter((_, j) => j !== i),
                    "arms",
                  )
                }
              >
                <Trash2 />
              </Button>
            </div>
          ))}
          {(errors.arms || total !== SPLIT_TOTAL) && (
            <p className="text-meta text-destructive-foreground">
              {errors.arms ??
                t("journeys.weights_total", { n: Math.round((total / SPLIT_TOTAL) * 1000) / 10 })}
            </p>
          )}
          <Button
            variant="outline"
            size="sm"
            className="self-start"
            disabled={arms.length >= 10}
            onClick={() =>
              put(
                [...arms, { key: String.fromCharCode(97 + arms.length), weight: 0, next: null }],
                "arms",
              )
            }
          >
            <Plus aria-hidden />
            {t("journeys.add_arm")}
          </Button>
        </>
      );
    }
    case "send":
      return <SendForm n={n} errors={errors} set={set} />;
    case "in_app": {
      const survey = n.survey !== undefined;
      return (
        <>
          <F label={t("journeys.in_app_kind")}>
            <Choice
              label={t("journeys.in_app_kind")}
              className="w-full"
              value={survey ? "survey" : "message"}
              onChange={(v) =>
                set(
                  v === "survey"
                    ? { survey: "", message: undefined }
                    : { message: "", survey: undefined },
                  "kind",
                )
              }
              options={[
                { value: "message", label: t("journeys.in_app_message") },
                { value: "survey", label: t("journeys.in_app_survey") },
              ]}
            />
          </F>
          {survey ? (
            <Text
              label={t("journeys.survey")}
              mono
              value={n.survey}
              error={errors.message ?? errors.survey}
              placeholder="srv_…"
              onChange={(v) => set({ survey: v }, "survey")}
            />
          ) : (
            <Text
              label={t("journeys.message_key")}
              mono
              value={n.message}
              error={errors.message}
              placeholder="upgrade-modal"
              onChange={(v) => set({ message: v }, "message")}
            />
          )}
          <DurationInput
            label={t("journeys.ttl")}
            optional
            value={n.ttl_ms}
            error={errors.ttl_ms}
            onChange={(ms) => set({ ttl_ms: ms }, "ttl_ms")}
          />
        </>
      );
    }
    case "action":
      return <ActionForm n={n} errors={errors} set={set} />;
    case "grant_offer":
      return (
        <>
          <Text
            label={t("journeys.offer")}
            mono
            value={n.offer}
            error={errors.offer}
            placeholder="winback"
            onChange={(v) => set({ offer: v }, "offer")}
          />
          <Json
            label={t("journeys.offer_value")}
            value={n.value}
            onChange={(v) => set({ value: v }, "value")}
          />
          <DurationInput
            label={t("journeys.ttl")}
            optional
            value={n.ttl_ms}
            error={errors.ttl_ms}
            onChange={(ms) => set({ ttl_ms: ms }, "ttl_ms")}
          />
        </>
      );
    default:
      return <p className="text-body text-muted-foreground">{t("journeys.node_no_settings")}</p>;
  }
}

const CHANNELS = ["email", "webhook", "slack", "discord"] as const;

function SendForm({
  n,
  errors,
  set,
}: {
  n: JNode;
  errors: Record<string, string>;
  set: (patch: Partial<JNode>, key: string) => void;
}) {
  const { project, env } = useScope();
  const channel = String(n.channel ?? "email");
  const template = typeof n.template === "string" && n.template ? n.template : null;
  const preview = useOpQuery<Preview>(
    "templates.render_preview",
    { env_id: env.id, key: template ?? "", ...(n.locale ? { locale: n.locale } : {}) },
    { enabled: !!template && can(project, "messaging:write"), staleTime: 60_000, retry: false },
  );
  return (
    <>
      <F label={t("journeys.channel")} hint={errors.channel}>
        <Choice
          label={t("journeys.channel")}
          className="w-full"
          value={channel}
          onChange={(v) => set({ channel: v, template: "" }, "channel")}
          options={CHANNELS.map((c) => ({
            value: c,
            label: t(`mk.channel_${c}` as MessageKey) ?? c,
          }))}
        />
      </F>
      <F label={t("journeys.template")} hint={errors.template}>
        <TemplatePicker
          value={template}
          channel={channel}
          onChange={(v) => set({ template: v ?? "" }, "template")}
        />
      </F>
      {template && preview.data && (
        <div className="h-64 overflow-hidden rounded-lg border">
          <MessagePreview
            preview={preview.data}
            view={channel === "email" ? "desktop" : "text"}
            stale={preview.isFetching}
          />
        </div>
      )}
      <Text
        label={t("journeys.topic")}
        mono
        optional
        value={n.topic}
        error={errors.topic}
        placeholder="product-updates"
        onChange={(v) => set({ topic: v }, "topic")}
      />
      <Text
        label={t("journeys.connection")}
        mono
        optional
        value={n.connection}
        error={errors.connection}
        placeholder="chn_…"
        onChange={(v) => set({ connection: v }, "connection")}
      />
      <Text
        label={t("journeys.locale")}
        mono
        optional
        value={n.locale}
        placeholder="en"
        onChange={(v) => set({ locale: v }, "locale")}
      />
    </>
  );
}

function ActionForm({
  n,
  errors,
  set,
}: {
  n: JNode;
  errors: Record<string, string>;
  set: (patch: Partial<JNode>, key: string) => void;
}) {
  const action = String(n.action ?? "kv.set");
  const base = (a: string): Partial<JNode> => ({
    action: a,
    key: undefined,
    value: undefined,
    ttl_ms: undefined,
    flag: undefined,
    variant: undefined,
    event: undefined,
    properties: undefined,
    connection: undefined,
    data: undefined,
  });
  return (
    <>
      <F label={t("journeys.action")} hint={errors.action}>
        <Choice
          label={t("journeys.action")}
          className="w-full"
          value={action}
          onChange={(v) => set(base(v), "action")}
          options={ACTIONS.map((a) => ({
            value: a,
            label: t(`journeys.action_${a.replace(".", "_")}` as MessageKey),
          }))}
        />
      </F>
      {(action === "kv.set" || action === "kv.delete") && (
        <Text
          label={t("journeys.kv_key")}
          mono
          value={n.key}
          error={errors.key}
          placeholder="onboarding_step"
          onChange={(v) => set({ key: v }, "key")}
        />
      )}
      {action === "kv.set" && (
        <>
          <Json
            key={action}
            label={t("journeys.kv_value")}
            value={n.value}
            onChange={(v) => set({ value: v }, "value")}
          />
          <DurationInput
            label={t("journeys.ttl")}
            optional
            value={n.ttl_ms}
            onChange={(ms) => set({ ttl_ms: ms }, "ttl_ms")}
          />
        </>
      )}
      {action === "flag.override" && (
        <>
          <Text
            label={t("journeys.flag")}
            mono
            value={n.flag}
            error={errors.flag}
            placeholder="new-checkout"
            onChange={(v) => set({ flag: v }, "flag")}
          />
          <Text
            label={t("journeys.variant")}
            mono
            value={n.variant}
            error={errors.variant}
            placeholder="on"
            onChange={(v) => set({ variant: v }, "variant")}
          />
          <DurationInput
            label={t("journeys.ttl")}
            optional
            value={n.ttl_ms}
            onChange={(ms) => set({ ttl_ms: ms }, "ttl_ms")}
          />
        </>
      )}
      {action === "event.track" && (
        <>
          <Text
            label={t("journeys.event")}
            mono
            value={n.event}
            error={errors.event}
            placeholder="nudge_sent"
            onChange={(v) => set({ event: v }, "event")}
          />
          <Json
            key={action}
            label={t("journeys.properties")}
            value={n.properties}
            onChange={(v) => set({ properties: v }, "properties")}
          />
        </>
      )}
      {action === "webhook" && (
        <>
          <Text
            label={t("journeys.connection")}
            mono
            value={n.connection}
            error={errors.connection}
            placeholder="chn_…"
            onChange={(v) => set({ connection: v }, "connection")}
          />
          <Json
            key={action}
            label={t("journeys.webhook_data")}
            value={n.data}
            error={errors.data}
            onChange={(v) => set({ data: v }, "data")}
          />
        </>
      )}
    </>
  );
}

// --- custom nodes --------------------------------------------------------------------------------------------------

function CustomForm({
  id,
  n,
  def,
  graph,
  defs,
  issues,
  set,
}: {
  id: string;
  n: JNode;
  def: CustomNodeType | undefined;
  graph: JourneyGraph;
  defs: NodeTypeDef[];
  issues: Issue[];
  set: (patch: Partial<JNode>, key: string) => void;
}) {
  const { org, project, env } = useScope();
  const earlier = upstreamCustom(graph, id, defs);
  if (!def)
    return (
      <p className="text-body text-destructive-foreground">
        {t("journeys.custom_missing", { node: String(n.node ?? "") })}
      </p>
    );
  return (
    <>
      <CustomNodeForm
        def={def}
        value={(n.settings as Record<string, unknown>) ?? {}}
        onChange={(settings) => set({ settings }, "settings")}
        variables={bindingVariables(earlier)}
        errors={fieldErrors(issues, "settings.")}
      />
      <Link
        to="/$org/$project/$env/hooks"
        params={{ org: org.slug, project: project.slug, env: env.slug }}
        search={{ tab: "nodes" }}
        className="self-start text-meta text-muted-foreground underline-offset-2 hover:text-foreground hover:underline"
      >
        {t("journeys.node_definition", { script: def.script ?? def.node })}
      </Link>
    </>
  );
}

/** The custom nodes that can run before `id` (its ancestors), with their output schemas: binding variables. */
export function upstreamCustom(g: JourneyGraph, id: string, defs: NodeTypeDef[]) {
  const parents = new Map<string, string[]>();
  for (const [src, n] of Object.entries(g.nodes))
    for (const v of Object.values(refsOf(n)))
      if (v) parents.set(v, [...(parents.get(v) ?? []), src]);
  const seen = new Set<string>();
  const stack = [...(parents.get(id) ?? [])];
  while (stack.length) {
    const x = stack.pop() as string;
    if (seen.has(x)) continue;
    seen.add(x);
    stack.push(...(parents.get(x) ?? []));
  }
  return [...seen]
    .map((x) => ({ id: x, node: g.nodes[x] }))
    .filter((x) => x.node?.type === "custom")
    .map((x) => ({ id: x.id, output: customDef(x.node, defs)?.output ?? null }));
}

function refsOf(n: JNode): Record<string, string | null> {
  const out: Record<string, string | null> = {};
  for (const k of ["next", "timeout_next", "else"])
    if (typeof n[k] === "string") out[k] = n[k] as string;
  for (const [k, list] of [
    ["cases", n.cases],
    ["arms", n.arms],
  ] as const)
    if (Array.isArray(list))
      list.forEach((c: { next?: string | null }, i: number) => {
        out[`${k}.${i}`] = c?.next ?? null;
      });
  for (const [p, v] of Object.entries((n.ports as Record<string, string | null>) ?? {}))
    out[`ports.${p}`] = v;
  return out;
}
