// The fix for "Rule n must split traffic" (experiments need a rule that splits between variants): edit one rule of
// the flag in place, prefilled with an even split over its variants. With an existing rule it asks whether to turn
// that rule into a split or add a splitting rule before it; without one it adds a rule for everyone left.
// Saves with `flags.update` (a protected env stores it as an approval request).
import { useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { useOpMutation } from "@/lib/api";
import {
  type EnvFlag,
  editableState,
  evenSplit,
  type Rule,
  ruleServe,
  withServe,
} from "@/lib/flags";
import { t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { KexInput } from "./kex-input";
import { nextRuleId } from "./rule-editor";
import { ServeEditor, serveValid } from "./serve-editor";
import { useApprovalSent } from "./use-flag";

type Mode = "convert" | "new";

/** The flag's rules after the fix, and the position of the edited rule in them. */
export function splitRules(rules: Rule[], index: number, mode: Mode, rule: Rule) {
  if (mode === "convert")
    return { rules: rules.map((r, i) => (i === index ? rule : r)), at: index };
  const at = index >= 0 ? index : rules.length;
  return { rules: [...rules.slice(0, at), rule, ...rules.slice(at)], at };
}

export function SplitRuleDialog({
  flag,
  ruleId,
  onClose,
  onSaved,
}: {
  flag: EnvFlag;
  /** the rule that does not split; null or unknown adds a new rule */
  ruleId: string | null;
  onClose: () => void;
  /** with the id of the splitting rule */
  onSaved: (ruleId: string) => void;
}) {
  const rules = editableState(flag).rules;
  const index = ruleId ? rules.findIndex((r) => r.id === ruleId) : -1;
  const variants = flag.variants.map((v) => v.key);
  const even = { split: evenSplit(variants) };
  const fresh = (): Rule => ({
    id: nextRuleId(rules),
    expr: index >= 0 ? (rules[index].expr ?? "true") : "true",
    ...even,
  });
  const [mode, setMode] = useState<Mode>(index >= 0 ? "convert" : "new");
  const [rule, setRule] = useState<Rule>(() =>
    index >= 0 ? withServe(rules[index], even) : fresh(),
  );
  const [exprOk, setExprOk] = useState(true);
  const next = splitRules(rules, index, mode, rule);
  const label = t("flags.rule_n", { n: next.at + 1 });
  const sent = useApprovalSent();
  const save = useOpMutation<EnvFlag>("flags.update", {
    onSuccess: () => {
      toast.success(t("fix.split_saved", { rule: label }));
      onSaved(rule.id as string);
      onClose();
    },
    onError: (e) => sent(e, onClose),
  });
  const s = ruleServe(rule);
  const ok = exprOk && serveValid(s) && s.variant === undefined && (s.split?.length ?? 0) >= 2;

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("fix.split_rule")}</DialogTitle>
        </DialogHeader>
        <form
          noValidate
          onSubmit={(e) => {
            e.preventDefault();
            if (ok)
              save.mutate({
                env_id: flag.env_id,
                key: flag.key,
                expected_version: flag.version,
                rules: next.rules,
              });
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            {index >= 0 && (
              <RadioGroup
                aria-label={t("fix.split_how")}
                className="flex flex-col gap-2"
                value={mode}
                onValueChange={(v) => {
                  setMode(v as Mode);
                  setRule(v === "convert" ? withServe(rules[index], even) : fresh());
                }}
              >
                {(
                  [
                    [
                      "convert",
                      t("fix.split_convert", { rule: t("flags.rule_n", { n: index + 1 }) }),
                    ],
                    ["new", t("fix.split_new", { rule: t("flags.rule_n", { n: index + 1 }) })],
                  ] as const
                ).map(([v, text]) => (
                  <Label
                    key={v}
                    className="flex items-center gap-3 rounded-lg border p-3 font-normal has-data-checked:border-brand"
                  >
                    <Radio value={v} />
                    {text}
                  </Label>
                ))}
              </RadioGroup>
            )}
            <div className="flex min-w-0 flex-col gap-1.5">
              <span className="text-micro text-muted-foreground uppercase">
                {t("flags.rule_if")}
              </span>
              <KexInput
                projectId={flag.project_id}
                label={t("flags.condition_of", { label })}
                value={rule.expr ?? ""}
                onChange={(expr) => setRule((r) => ({ ...r, expr }))}
                onValidity={setExprOk}
              />
            </div>
            <div className="flex min-w-0 flex-col gap-1.5">
              <span className="text-micro text-muted-foreground uppercase">
                {t("flags.rule_then")}
              </span>
              <ServeEditor
                label={label}
                variants={variants}
                value={s}
                onChange={(v) => setRule((r) => withServe(r, v))}
              />
            </div>
            {save.isError && (
              <p role="alert" className="text-destructive-foreground text-meta">
                {errorMessage(save.error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={save.isPending}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
