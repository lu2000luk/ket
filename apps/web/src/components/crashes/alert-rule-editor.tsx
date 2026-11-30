// The crash alert rule editor (06 §2.10): name, any/all conditions, filters, actions (Discord, Slack, email,
// webhook, PagerDuty, Teams; URLs inline or by secret name), the per-issue interval and the email digest. It builds
// the `crash_alert_rules.create` / `.update` input; the server validates (errors show in the dialog).

import { Plus, X } from "lucide-react";
import { type ComponentProps, type FormEvent, type ReactNode, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Sheet,
  SheetBody,
  SheetClose,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import {
  ACTION_TYPES,
  type AlertRule,
  CONDITION_TYPES,
  FILTER_TYPES,
  type Json,
} from "@/lib/crashes";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

export interface RuleDraft {
  name: string;
  match: "any" | "all";
  conditions: Json[];
  filters: Json[];
  actions: Json[];
  action_interval_s: number;
  digest: AlertRule["digest"];
  enabled: boolean;
}

export const emptyRule = (): RuleDraft => ({
  name: "",
  match: "any",
  conditions: [{ type: "new_issue" }],
  filters: [],
  actions: [{ type: "discord", url: "" }],
  action_interval_s: 1800,
  digest: null,
  enabled: true,
});

export const draftOf = (r: AlertRule): RuleDraft => ({
  name: r.name,
  match: r.match,
  conditions: r.conditions,
  filters: r.filters,
  actions: r.actions,
  action_interval_s: r.action_interval_s,
  digest: r.digest,
  enabled: r.enabled,
});

const list = (s: string) =>
  s
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);
const str = (v: unknown) => (v == null ? "" : Array.isArray(v) ? v.join(", ") : String(v));

const WINDOWS = [60, 300, 900, 3600, 21_600, 86_400];

/** Label of a condition window; rules made through the API may use any 60..86400 s. */
export const windowLabel = (s: number) =>
  WINDOWS.includes(s)
    ? t(`alerts.window_${s}` as MessageKey)
    : t("alerts.interval_min", { n: Math.round(s / 60) });

/**
 * Comma-separated list input. Keeps its own text (so a trailing comma survives typing) but
 * resyncs when the value changes from outside: a row removed above it or a type switch.
 */
function ListInput({
  value,
  onChange,
  ...props
}: Omit<ComponentProps<typeof Input>, "value" | "onChange" | "defaultValue"> & {
  value: unknown;
  onChange: (v: string[]) => void;
}) {
  const joined = str(value);
  const [text, setText] = useState(joined);
  const [seen, setSeen] = useState(joined);
  if (joined !== seen) {
    setSeen(joined);
    if (str(list(text)) !== joined) setText(joined);
  }
  return (
    <Input
      {...props}
      value={text}
      onChange={(e) => {
        setText(e.target.value);
        onChange(list(e.target.value));
      }}
    />
  );
}

/** Drops empty optional fields the server would reject (`url: ""` next to a `url_secret`). */
export function cleanRule(d: RuleDraft): RuleDraft {
  const clean = (o: Json) =>
    Object.fromEntries(
      Object.entries(o).filter(([, v]) => v !== "" && v !== undefined && v !== null),
    );
  return {
    ...d,
    conditions: d.conditions.map(clean),
    filters: d.filters.map(clean),
    actions: d.actions.map(clean),
  };
}

export function RuleDialog({
  open,
  onOpenChange,
  initial,
  onSubmit,
  pending,
  error,
  editing,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  initial: RuleDraft;
  onSubmit: (d: RuleDraft) => void;
  pending?: boolean;
  error?: unknown;
  editing: boolean;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:40rem]">
        {/* remount per opened rule so the form starts from it */}
        {open && (
          <RuleForm
            initial={initial}
            onSubmit={onSubmit}
            pending={pending}
            error={error}
            editing={editing}
          />
        )}
      </SheetPopup>
    </Sheet>
  );
}

function RuleForm({
  initial,
  onSubmit,
  pending,
  error,
  editing,
}: {
  initial: RuleDraft;
  onSubmit: (d: RuleDraft) => void;
  pending?: boolean;
  error?: unknown;
  editing: boolean;
}) {
  const [d, setD] = useState<RuleDraft>(initial);
  const set = <K extends keyof RuleDraft>(k: K, v: RuleDraft[K]) => setD((x) => ({ ...x, [k]: v }));
  const setAt = (k: "conditions" | "filters" | "actions", i: number, v: Json) =>
    setD((x) => ({ ...x, [k]: x[k].map((o, j) => (j === i ? v : o)) }));
  const remove = (k: "conditions" | "filters" | "actions", i: number) =>
    setD((x) => ({ ...x, [k]: x[k].filter((_, j) => j !== i) }));
  const add = (k: "conditions" | "filters" | "actions", v: Json) =>
    setD((x) => ({ ...x, [k]: [...x[k], v] }));

  function submit(e: FormEvent) {
    e.preventDefault();
    onSubmit(cleanRule(d));
  }

  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{editing ? t("alerts.edit") : t("alerts.new")}</SheetTitle>
        <SheetDescription>{t("alerts.editor_body")}</SheetDescription>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-5">
        <Field>
          <FieldLabel>{t("alerts.name")}</FieldLabel>
          <Input
            required
            maxLength={200}
            value={d.name}
            onChange={(e) => set("name", e.target.value)}
          />
        </Field>

        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 flex items-center gap-2 font-medium text-sm">
            {t("alerts.conditions")}
            <Choice
              label={t("alerts.match")}
              value={d.match}
              options={[
                { value: "any", label: t("alerts.match_any") },
                { value: "all", label: t("alerts.match_all") },
              ]}
              onChange={(v) => set("match", v as "any" | "all")}
            />
          </legend>
          {d.conditions.map((c, i) => (
            <Row
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional and edited in place
              key={i}
              label={t("alerts.condition_n", { n: i + 1 })}
              onRemove={d.conditions.length > 1 ? () => remove("conditions", i) : undefined}
            >
              <Choice
                label={t("alerts.condition_type")}
                value={String(c.type)}
                options={CONDITION_TYPES.map((x) => ({
                  value: x,
                  label: t(`alerts.cond_${x}` as MessageKey),
                }))}
                onChange={(type) =>
                  setAt(
                    "conditions",
                    i,
                    type === "frequency" || type === "users"
                      ? { type, count: 10, window_s: 3600 }
                      : type === "priority_at_least"
                        ? { type, priority: 4 }
                        : { type },
                  )
                }
              />
              {(c.type === "frequency" || c.type === "users") && (
                <>
                  <Input
                    aria-label={t("alerts.count")}
                    type="number"
                    min={1}
                    className="w-24"
                    value={str(c.count)}
                    onChange={(e) =>
                      setAt("conditions", i, { ...c, count: Number(e.target.value) })
                    }
                  />
                  <span className="text-muted-foreground text-sm">{t("alerts.within")}</span>
                  <Choice
                    label={t("alerts.window")}
                    value={String(c.window_s)}
                    options={WINDOWS.concat(
                      WINDOWS.includes(Number(c.window_s)) ? [] : [Number(c.window_s)],
                    ).map((w) => ({
                      value: String(w),
                      label: windowLabel(w),
                    }))}
                    onChange={(w) => setAt("conditions", i, { ...c, window_s: Number(w) })}
                  />
                </>
              )}
              {c.type === "priority_at_least" && (
                <Choice
                  label={t("issues.priority")}
                  value={String(c.priority)}
                  options={[5, 4, 3, 2, 1].map((p) => ({
                    value: String(p),
                    label: t("issues.priority_n", { n: p }),
                  }))}
                  onChange={(p) => setAt("conditions", i, { ...c, priority: Number(p) })}
                />
              )}
            </Row>
          ))}
          {d.conditions.length < 10 && (
            <div>
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => add("conditions", { type: "regression" })}
              >
                <Plus aria-hidden />
                {t("alerts.add_condition")}
              </Button>
            </div>
          )}
        </fieldset>

        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 font-medium text-sm">{t("alerts.filters")}</legend>
          {d.filters.length === 0 && (
            <p className="text-muted-foreground text-sm">{t("alerts.no_filters")}</p>
          )}
          {d.filters.map((f, i) => (
            <Row
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional and edited in place
              key={i}
              label={t("alerts.filter_n", { n: i + 1 })}
              onRemove={() => remove("filters", i)}
            >
              <Choice
                label={t("alerts.filter_type")}
                value={String(f.type)}
                options={FILTER_TYPES.map((x) => ({
                  value: x,
                  label: t(`alerts.filter_${x}` as MessageKey),
                }))}
                onChange={(type) =>
                  setAt(
                    "filters",
                    i,
                    type === "tag"
                      ? { type, key: "", value: "" }
                      : type === "handled"
                        ? { type, value: false }
                        : { type, in: [] },
                  )
                }
              />
              {(f.type === "level" || f.type === "client" || f.type === "release") && (
                <ListInput
                  aria-label={t("alerts.filter_values")}
                  className="min-w-48 flex-1"
                  placeholder={t(
                    f.type === "level" ? "alerts.levels_placeholder" : "alerts.values_placeholder",
                  )}
                  value={f.in}
                  onChange={(v) => setAt("filters", i, { ...f, in: v })}
                />
              )}
              {f.type === "tag" && (
                <>
                  <Input
                    aria-label={t("alerts.tag_key")}
                    className="w-32"
                    maxLength={32}
                    value={str(f.key)}
                    onChange={(e) => setAt("filters", i, { ...f, key: e.target.value })}
                  />
                  <span>=</span>
                  <Input
                    aria-label={t("alerts.tag_value")}
                    className="w-40"
                    maxLength={200}
                    value={str(f.value)}
                    onChange={(e) => setAt("filters", i, { ...f, value: e.target.value })}
                  />
                </>
              )}
              {f.type === "handled" && (
                <Choice
                  label={t("alerts.filter_handled")}
                  value={String(f.value)}
                  options={[
                    { value: "false", label: t("crashes.unhandled") },
                    { value: "true", label: t("crashes.handled") },
                  ]}
                  onChange={(v) => setAt("filters", i, { ...f, value: v === "true" })}
                />
              )}
            </Row>
          ))}
          {d.filters.length < 20 && (
            <div>
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => add("filters", { type: "level", in: ["fatal"] })}
              >
                <Plus aria-hidden />
                {t("alerts.add_filter")}
              </Button>
            </div>
          )}
        </fieldset>

        <fieldset className="flex flex-col gap-2">
          <legend className="mb-1 font-medium text-sm">{t("alerts.actions")}</legend>
          {d.actions.map((a, i) => (
            <Row
              // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional and edited in place
              key={i}
              label={t("alerts.action_n", { n: i + 1 })}
              onRemove={d.actions.length > 1 ? () => remove("actions", i) : undefined}
            >
              <ActionFields a={a} onChange={(v) => setAt("actions", i, v)} />
            </Row>
          ))}
          {d.actions.length < 10 && (
            <div>
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => add("actions", { type: "email", to: [] })}
              >
                <Plus aria-hidden />
                {t("alerts.add_action")}
              </Button>
            </div>
          )}
        </fieldset>

        <div className="flex flex-wrap items-end gap-4">
          <Field>
            <FieldLabel>{t("alerts.interval")}</FieldLabel>
            <Choice
              label={t("alerts.interval")}
              value={String(d.action_interval_s)}
              options={[300, 1800, 3600, 21_600, 86_400, 604_800]
                .concat(
                  [300, 1800, 3600, 21_600, 86_400, 604_800].includes(d.action_interval_s)
                    ? []
                    : [d.action_interval_s],
                )
                .map((s) => ({
                  value: String(s),
                  label: t("alerts.interval_min", { n: Math.round(s / 60) }),
                }))}
              onChange={(v) => set("action_interval_s", Number(v))}
            />
            <FieldDescription>{t("alerts.interval_help")}</FieldDescription>
          </Field>
          <Label className="flex items-center gap-2">
            <Switch checked={d.enabled} onCheckedChange={(v) => set("enabled", v)} />
            {t("alerts.enabled")}
          </Label>
        </div>
        <OptionalFields>
          <OptionalField label={t("alerts.digest")} set={!!d.digest}>
            <Field>
              <FieldLabel>{t("alerts.digest")}</FieldLabel>
              <Choice
                label={t("alerts.digest")}
                value={d.digest ?? "off"}
                options={["off", "hour", "day", "week"].map((x) => ({
                  value: x,
                  label: t(`alerts.digest_${x}` as MessageKey),
                }))}
                onChange={(v) => set("digest", v === "off" ? null : (v as "hour" | "day" | "week"))}
              />
              <FieldDescription>{t("alerts.digest_help")}</FieldDescription>
            </Field>
          </OptionalField>
        </OptionalFields>
        {error != null && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {errorMessage(error)}
          </p>
        )}
      </SheetBody>
      <SheetFooter>
        <SheetClose render={<Button variant="outline" />}>{t("common.cancel")}</SheetClose>
        <Button type="submit" loading={pending}>
          {t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

function Row({
  label,
  onRemove,
  children,
}: {
  label: string;
  onRemove?: () => void;
  children: ReactNode;
}) {
  return (
    // biome-ignore lint/a11y/useSemanticElements: a labelled group of inputs, not a form section
    <div
      role="group"
      aria-label={label}
      className="flex flex-wrap items-center gap-2 rounded-md border p-2"
    >
      {children}
      {onRemove && (
        <Button
          type="button"
          variant="ghost"
          size="icon-sm"
          className="ms-auto"
          aria-label={t("alerts.remove", { what: label })}
          onClick={onRemove}
        >
          <X aria-hidden />
        </Button>
      )}
    </div>
  );
}

const TARGET = ["discord", "slack", "webhook", "msteams"];

function ActionFields({ a, onChange }: { a: Json; onChange: (a: Json) => void }) {
  const type = String(a.type);
  const bySecret = a.url_secret != null || (type === "slack" && a.token_secret != null);
  const slackApp = type === "slack" && a.token_secret != null;
  return (
    <>
      <Choice
        label={t("alerts.action_type")}
        value={type}
        options={ACTION_TYPES.map((x) => ({
          value: x,
          label: t(`alerts.action_${x}` as MessageKey),
          icon: kindIcon(x === "msteams" ? "teams" : x),
        }))}
        onChange={(v) =>
          onChange(
            v === "email"
              ? { type: v, to: [] }
              : v === "pagerduty"
                ? { type: v, routing_key_secret: "" }
                : { type: v, url: "" },
          )
        }
      />
      {TARGET.includes(type) && (
        <>
          <Choice
            label={t("alerts.target")}
            value={slackApp ? "app" : bySecret ? "secret" : "url"}
            options={[
              { value: "url", label: t("alerts.target_url") },
              { value: "secret", label: t("alerts.target_secret") },
              ...(type === "slack" ? [{ value: "app", label: t("alerts.target_slack_app") }] : []),
            ]}
            onChange={(v) => {
              const keep =
                type === "discord"
                  ? { mention: a.mention, attach: a.attach }
                  : type === "webhook"
                    ? { secret: a.secret }
                    : {};
              onChange(
                v === "app"
                  ? { type, token_secret: "", channel: "" }
                  : v === "secret"
                    ? { type, url_secret: "", ...keep }
                    : { type, url: "", ...keep },
              );
            }}
          />
          {slackApp ? (
            <>
              <Input
                aria-label={t("alerts.token_secret")}
                placeholder={t("alerts.token_secret")}
                className="w-40 font-mono"
                value={str(a.token_secret)}
                onChange={(e) => onChange({ ...a, token_secret: e.target.value })}
              />
              <Input
                aria-label={t("alerts.channel")}
                placeholder="#alerts"
                className="w-32"
                maxLength={80}
                value={str(a.channel)}
                onChange={(e) => onChange({ ...a, channel: e.target.value })}
              />
            </>
          ) : bySecret ? (
            <Input
              aria-label={t("alerts.secret_name")}
              placeholder={t("alerts.secret_name")}
              className="w-48 font-mono"
              value={str(a.url_secret)}
              onChange={(e) => onChange({ ...a, url_secret: e.target.value })}
            />
          ) : (
            <Input
              aria-label={t("alerts.url")}
              type="url"
              placeholder="https://"
              className="min-w-56 flex-1"
              maxLength={2000}
              value={str(a.url)}
              onChange={(e) => onChange({ ...a, url: e.target.value })}
            />
          )}
        </>
      )}
      {type === "discord" && (
        <>
          <Choice
            label={t("alerts.mention")}
            value={str(a.mention) || "none"}
            options={["none", "here", "everyone"].map((m) => ({
              value: m,
              label: t(`alerts.mention_${m}` as MessageKey),
            }))}
            onChange={(m) => onChange({ ...a, mention: m === "none" ? null : m })}
          />
          <Label className="flex items-center gap-2 text-sm">
            <Switch
              checked={a.attach !== false}
              onCheckedChange={(v) => onChange({ ...a, attach: v })}
            />
            {t("alerts.attach")}
          </Label>
        </>
      )}
      {type === "webhook" && (
        <Input
          aria-label={t("alerts.signing_secret")}
          placeholder={t("alerts.signing_secret")}
          className="w-40 font-mono"
          value={str(a.secret)}
          onChange={(e) => onChange({ ...a, secret: e.target.value })}
        />
      )}
      {type === "email" && (
        <ListInput
          aria-label={t("alerts.email_to")}
          placeholder="oncall@example.com, dev@example.com"
          className="min-w-56 flex-1"
          value={a.to}
          onChange={(v) => onChange({ ...a, to: v })}
        />
      )}
      {type === "pagerduty" && (
        <>
          <Input
            aria-label={t("alerts.routing_key_secret")}
            placeholder={t("alerts.routing_key_secret")}
            className="w-48 font-mono"
            value={str(a.routing_key_secret)}
            onChange={(e) => onChange({ ...a, routing_key_secret: e.target.value })}
          />
          <Choice
            label={t("alerts.severity")}
            value={str(a.severity) || "auto"}
            options={["auto", "critical", "error", "warning", "info"].map((s) => ({
              value: s,
              label: t(`alerts.severity_${s}` as MessageKey),
            }))}
            onChange={(s) => onChange({ ...a, severity: s === "auto" ? null : s })}
          />
        </>
      )}
    </>
  );
}
