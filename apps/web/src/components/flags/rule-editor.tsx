// `<RuleEditor>` (08 §2.1): ordered targeting rules, each a KEX condition and what it serves; first match wins.
import { ArrowDown, ArrowUp, Plus, Trash2 } from "lucide-react";
import { type ReactNode, useEffect, useRef } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { describeServe, type Rule, ruleServe, withServe } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { KexInput, LocalityBadge } from "./kex-input";
import { ServeEditor } from "./serve-editor";

/** The first `r<n>` id no rule uses (the server's own scheme, 05 §4.4). */
export function nextRuleId(rules: Rule[]): string {
  const taken = new Set(rules.map((r) => r.id));
  let n = 1;
  while (taken.has(`r${n}`)) n++;
  return `r${n}`;
}

/** Moves focus after a row is added (its first field) or removed (the Add button), so it is never lost. */
export function useRowFocus<T extends HTMLElement>(count: number) {
  const list = useRef<T>(null);
  const add = useRef<HTMLButtonElement>(null);
  const next = useRef<"row" | "add" | null>(null);
  // biome-ignore lint/correctness/useExhaustiveDependencies: runs when the row count changes
  useEffect(() => {
    const to = next.current;
    next.current = null;
    if (to === "add") add.current?.focus();
    if (to === "row")
      list.current
        ?.querySelector<HTMLElement>(":scope > :last-child :is(input, button, [role=combobox])")
        ?.focus();
  }, [count]);
  return { list, add, focus: (to: "row" | "add") => (next.current = to) };
}

export function RuleEditor({
  projectId,
  rules,
  variants,
  compiled,
  onChange,
  onValidity,
  marker,
}: {
  projectId: string;
  rules: Rule[];
  variants: string[];
  /** the saved rules (with `locality`), by id */
  compiled: Record<string, Rule>;
  onChange: (rules: Rule[]) => void;
  onValidity: (id: string, ok: boolean) => void;
  /** badges after a rule's title: its experiment, its rollout plan */
  marker?: (ruleId: string) => ReactNode;
}) {
  const rows = useRowFocus<HTMLOListElement>(rules.length);
  const set = (i: number, r: Rule) => onChange(rules.map((x, j) => (j === i ? r : x)));
  const move = (i: number, d: -1 | 1) => {
    const next = [...rules];
    [next[i], next[i + d]] = [next[i + d], next[i]];
    onChange(next);
  };

  return (
    <div className="flex flex-col gap-3">
      {rules.length === 0 && (
        <p className="rounded-xl border border-dashed px-4 py-6 text-center text-meta text-muted-foreground">
          {t("flags.no_rules")}
        </p>
      )}
      <ol
        ref={rows.list}
        className={rules.length ? "flex flex-col divide-y rounded-xl border bg-card" : "hidden"}
        aria-label={t("flags.rules")}
      >
        {rules.map((r, i) => {
          const label = t("flags.rule_n", { n: i + 1 });
          const id = r.id ?? `#${i}`;
          return (
            <li key={id} className="flex min-w-0 flex-col gap-4 p-4">
              <div className="flex min-w-0 flex-wrap items-center gap-2">
                <span className="flex size-5 shrink-0 items-center justify-center rounded-sm bg-muted text-micro text-muted-foreground tabular-nums">
                  {i + 1}
                </span>
                <h3 className="font-semibold text-body">{label}</h3>
                <code className="text-mono text-muted-foreground">{id}</code>
                <LocalityBadge
                  locality={compiled[id]?.expr === r.expr ? compiled[id]?.locality : undefined}
                />
                {marker?.(id)}
                <span className="min-w-0 truncate text-meta text-muted-foreground">
                  {describeServe(ruleServe(r))}
                </span>
                <div className="ms-auto flex gap-1">
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.rule_up", { label })}
                    disabled={i === 0}
                    onClick={() => move(i, -1)}
                  >
                    <ArrowUp aria-hidden />
                  </Button>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.rule_down", { label })}
                    disabled={i === rules.length - 1}
                    onClick={() => move(i, 1)}
                  >
                    <ArrowDown aria-hidden />
                  </Button>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("flags.rule_remove", { label })}
                    onClick={() => {
                      onValidity(id, true);
                      rows.focus("add");
                      onChange(rules.filter((_, j) => j !== i));
                    }}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </div>
              </div>
              <Input
                aria-label={t("flags.rule_name_of", { label })}
                placeholder={t("flags.rule_name")}
                value={r.name ?? ""}
                onChange={(e) => {
                  const { name: _n, ...rest } = r;
                  set(i, e.target.value ? { ...rest, name: e.target.value } : rest);
                }}
              />
              <div className="grid min-w-0 gap-4 xl:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
                <div className="flex min-w-0 flex-col gap-1.5">
                  <span className="text-micro text-muted-foreground uppercase">
                    {t("flags.rule_if")}
                  </span>
                  <KexInput
                    projectId={projectId}
                    label={t("flags.condition_of", { label })}
                    value={r.expr ?? ""}
                    onChange={(expr) => set(i, { ...r, expr })}
                    onValidity={(ok) => onValidity(id, ok)}
                  />
                </div>
                <div className="flex min-w-0 flex-col gap-1.5">
                  <span className="text-micro text-muted-foreground uppercase">
                    {t("flags.rule_then")}
                  </span>
                  <ServeEditor
                    label={label}
                    variants={variants}
                    value={ruleServe(r)}
                    onChange={(s) => set(i, withServe(r, s))}
                  />
                </div>
              </div>
            </li>
          );
        })}
      </ol>
      <div>
        <Button
          ref={rows.add}
          variant="outline"
          onClick={() => {
            rows.focus("row");
            onChange([...rules, { id: nextRuleId(rules), expr: "", serve: variants.at(-1) ?? "" }]);
          }}
        >
          <Plus aria-hidden />
          {t("flags.add_rule")}
        </Button>
      </div>
    </div>
  );
}
