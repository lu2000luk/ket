// Edits a list of filters or cohort rules (02 §10.2, §10.6): scope, property or event, operator, value. Values are
// typed as text and converted per operator (`ruleValue`): lists comma separated, numbers parsed, JSON when it parses.
// Compact (28 px controls): it sits in list toolbars and editors alike; each rule is one row.
import { Plus, X } from "lucide-react";
import { useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { FILTER_OPS, OPS_NONE, type Rule, ruleText, ruleValue } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { Choice, type Option } from "./parts";

export type RuleScope = "event" | "user" | "cohort" | "behavior" | "group";

const BEHAVIOR_OPS = ["gte", "gt", "lt", "lte", "eq", "first"];
// user-scope properties Ket derives (02 §9.7): any of the user's platforms, e.g. `$os_name` android, `$os_type` desktop
const USER_VIRTUAL_PROPS = ["$os_name", "$os_type"];

function blank(scope: RuleScope): Rule {
  if (scope === "cohort") return { scope, op: "in", value: "" };
  if (scope === "behavior") return { scope, event: "", op: "gte", value: 1, days: 30 };
  return { scope, prop: "", op: "eq", value: "" };
}

export function RulesEditor({
  rules,
  onChange,
  scopes,
  cohorts = [],
  label,
  ops: allowed,
}: {
  /** the operators the target accepts (the live tail takes fewer), default all of `FILTER_OPS` */
  ops?: readonly string[];
  rules: Rule[];
  onChange: (rules: Rule[]) => void;
  scopes: RuleScope[];
  /** cohorts a `cohort` rule can name */
  cohorts?: Option[];
  label: string;
}) {
  // the raw text of each value field, so "1," stays editable while it is typed
  const [texts, setTexts] = useState<string[]>(() => rules.map((r) => ruleText(r.value)));
  const userProps = useId();
  const scopeOptions = scopes.map((s) => ({
    value: s,
    label: t(`rules.scope_${s}` as MessageKey),
  }));

  function update(i: number, patch: Partial<Rule>, text?: string) {
    const next = rules.map((r, j) => (j === i ? { ...r, ...patch } : r));
    if (text !== undefined) setTexts((ts) => ts.map((x, j) => (j === i ? text : x)));
    onChange(next);
  }

  function setScope(i: number, scope: RuleScope) {
    setTexts((ts) => ts.map((x, j) => (j === i ? "" : x)));
    onChange(rules.map((r, j) => (j === i ? blank(scope) : r)));
  }

  return (
    <fieldset className="flex flex-col gap-2">
      <legend className="sr-only">{label}</legend>
      {scopes.includes("user") && (
        <datalist id={userProps}>
          {USER_VIRTUAL_PROPS.map((p) => (
            <option key={p} value={p} />
          ))}
        </datalist>
      )}
      {rules.map((r, i) => {
        const n = i + 1;
        const scope = r.scope as RuleScope;
        const ops =
          scope === "cohort"
            ? ["in", "nin"]
            : scope === "behavior"
              ? BEHAVIOR_OPS
              : [...(allowed ?? FILTER_OPS)];
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: rules have no identity besides their position
          <div key={i} className="flex flex-wrap items-center gap-2" data-testid="rule">
            {scopes.length > 1 && (
              <Choice
                size="sm"
                label={t("rules.scope_label", { n })}
                value={scope}
                options={scopeOptions}
                onChange={(v) => setScope(i, v as RuleScope)}
              />
            )}
            {scope === "behavior" ? (
              <Input
                size="sm"
                aria-label={t("rules.event_label", { n })}
                placeholder={t("rules.event")}
                className="w-40"
                value={r.event ?? ""}
                onChange={(e) => update(i, { event: e.target.value })}
              />
            ) : scope !== "cohort" ? (
              <Input
                size="sm"
                aria-label={t("rules.prop_label", { n })}
                placeholder={t("rules.prop")}
                className="w-40"
                list={scope === "user" ? userProps : undefined}
                value={r.prop ?? ""}
                onChange={(e) => update(i, { prop: e.target.value })}
              />
            ) : null}
            <Choice
              size="sm"
              label={t("rules.op_label", { n })}
              value={r.op}
              options={ops.map((o) => ({ value: o, label: t(`fop.${o}` as MessageKey) }))}
              onChange={(op) =>
                update(i, {
                  op,
                  value:
                    scope === "behavior" || scope === "cohort"
                      ? r.value
                      : ruleValue(op, texts[i] ?? ""),
                })
              }
            />
            {scope === "cohort" ? (
              <Choice
                size="sm"
                label={t("rules.cohort_label", { n })}
                value={String(r.value ?? "")}
                options={cohorts}
                onChange={(v) => update(i, { value: v })}
                className="min-w-48"
              />
            ) : scope === "behavior" ? (
              <>
                {r.op !== "first" && (
                  <Input
                    size="sm"
                    aria-label={t("rules.count_label", { n })}
                    type="number"
                    min={0}
                    className="w-20"
                    value={String(r.value ?? "")}
                    onChange={(e) => update(i, { value: Number(e.target.value) })}
                  />
                )}
                {/* the "in the last N days" phrase wraps as one unit in narrow columns */}
                <span className="flex items-center gap-2 whitespace-nowrap">
                  <span className="text-meta text-muted-foreground">{t("rules.in_last")}</span>
                  <Input
                    size="sm"
                    aria-label={t("rules.days_label", { n })}
                    type="number"
                    min={1}
                    max={1100}
                    className="w-20"
                    value={String(r.days ?? 30)}
                    onChange={(e) => update(i, { days: Number(e.target.value) })}
                  />
                  <span className="text-meta text-muted-foreground">{t("rules.days")}</span>
                </span>
              </>
            ) : r.op === "is_set" || r.op === "is_not_set" ? null : (
              <Input
                size="sm"
                aria-label={t("rules.value_label", { n })}
                placeholder={
                  r.op === "in" || r.op === "nin" || r.op === "between"
                    ? t("rules.value_list")
                    : t("rules.value")
                }
                className="w-auto min-w-28 flex-1"
                value={texts[i] ?? ""}
                onChange={(e) =>
                  update(i, { value: ruleValue(r.op, e.target.value) }, e.target.value)
                }
              />
            )}
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("rules.remove", { n })}
              onClick={() => {
                setTexts((ts) => ts.filter((_, j) => j !== i));
                onChange(rules.filter((_, j) => j !== i));
              }}
            >
              <X aria-hidden />
            </Button>
          </div>
        );
      })}
      <div>
        <Button
          size="sm"
          variant="ghost"
          onClick={() => {
            setTexts((ts) => [...ts, ""]);
            onChange([...rules, blank(scopes[0])]);
          }}
        >
          <Plus aria-hidden />
          {t("rules.add")}
        </Button>
      </div>
    </fieldset>
  );
}

/** Rules a server accepts: incomplete rows (no property, event, cohort, or a value the operator needs) left out. */
export function completeRules(rules: Rule[]): Rule[] {
  return rules.filter((r) =>
    r.scope === "cohort"
      ? !!r.value
      : r.scope === "behavior"
        ? !!r.event
        : !!r.prop && ((OPS_NONE as readonly string[]).includes(r.op) || r.value !== undefined),
  );
}
