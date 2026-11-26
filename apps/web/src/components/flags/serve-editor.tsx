// What a rule (or the default) serves (05 §4.4): one variant, or a percentage rollout with variant weights. Rollout
// and weights are stored as integers in 0..100000 (05 §4.1) and edited as percent with three decimals.

import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { Slider } from "@/components/ui/slider";
import {
  evenSplit,
  FULL,
  formatPercent,
  type Serve,
  splitTotal,
  toPercent,
  toUnits,
} from "@/lib/flags";
import { t } from "@/lib/i18n";
import { Choice } from "./choice";

export function serveValid(s: Serve): boolean {
  if (s.variant !== undefined) return s.variant !== "";
  return (s.split?.length ?? 0) > 0 && splitTotal(s.split) === FULL;
}

function PercentInput({
  label,
  units,
  onChange,
}: {
  label: string;
  units: number;
  onChange: (units: number) => void;
}) {
  const clamp = (n: number) => Math.min(FULL, Math.max(0, toUnits(n)));
  // the typed text is kept while it means `units` (or is empty), so clearing to retype does not snap to 0
  const [text, setText] = useState(String(toPercent(units)));
  const shown = text === "" || clamp(Number(text)) === units ? text : String(toPercent(units));
  return (
    <div className="flex items-center gap-1">
      <Input
        aria-label={label}
        type="number"
        min={0}
        max={100}
        step={0.001}
        className="w-20 text-end tabular-nums"
        value={shown}
        onChange={(e) => {
          setText(e.target.value);
          const n = Number(e.target.value);
          if (e.target.value !== "" && Number.isFinite(n)) onChange(clamp(n));
        }}
        onBlur={() => setText(String(toPercent(units)))}
      />
      <span className="text-muted-foreground text-sm">%</span>
    </div>
  );
}

/** The split as one stacked bar (palette order, labelled below), so the weights read at a glance. */
export function SplitBar({ split, variants }: { split: [string, number][]; variants: string[] }) {
  const color = (k: string) => `var(--chart-${(Math.max(0, variants.indexOf(k)) % 10) + 1})`;
  return (
    <div className="flex flex-col gap-1.5">
      <div aria-hidden className="flex h-2 w-full max-w-sm overflow-hidden rounded-full bg-muted">
        {split.map(([k, w]) => (
          <div key={k} style={{ width: `${(w / FULL) * 100}%`, background: color(k) }} />
        ))}
      </div>
      <ul className="flex flex-wrap gap-x-3 gap-y-1 text-meta text-muted-foreground">
        {split.map(([k, w]) => (
          <li key={k} className="flex items-center gap-1.5">
            <span aria-hidden className="size-2 rounded-sm" style={{ background: color(k) }} />
            <span className="text-mono text-foreground">{k}</span>
            <span className="tabular-nums">{formatPercent(w)}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

export function ServeEditor({
  label,
  variants,
  value,
  onChange,
}: {
  /** names the controls ("Default", "Rule 2") */
  label: string;
  variants: string[];
  value: Serve;
  onChange: (s: Serve) => void;
}) {
  const mode = value.variant !== undefined ? "variant" : "rollout";
  const split = value.split ?? [];
  const weight = (k: string) => split.find(([v]) => v === k)?.[1] ?? 0;
  const total = splitTotal(split);

  function setWeight(k: string, w: number) {
    const next = variants.map((v): [string, number] => [v, v === k ? w : weight(v)]);
    onChange({ ...value, split: next.filter(([, x]) => x > 0) });
  }

  return (
    <div className="flex flex-col gap-3">
      <RadioGroup
        aria-label={t("flags.serve_mode", { label })}
        className="flex flex-row gap-4"
        value={mode}
        onValueChange={(m) =>
          onChange(
            m === "variant"
              ? { variant: split[0]?.[0] ?? variants[0] ?? "" }
              : { rollout: FULL, split: evenSplit(variants) },
          )
        }
      >
        <Label className="flex items-center gap-2">
          <Radio value="variant" />
          {t("flags.serve_variant")}
        </Label>
        <Label className="flex items-center gap-2">
          <Radio value="rollout" />
          {t("flags.serve_rollout")}
        </Label>
      </RadioGroup>
      {mode === "variant" ? (
        <Choice
          label={t("flags.serve_which", { label })}
          className="max-w-xs"
          value={value.variant ?? null}
          options={variants.map((v) => [v, v])}
          onChange={(v) => onChange({ variant: v })}
        />
      ) : (
        <div className="flex flex-col gap-3">
          <div className="flex min-w-0 items-center gap-3">
            <span className="w-24 shrink-0 text-sm">{t("flags.rollout")}</span>
            <Slider
              className="min-w-0 max-w-sm flex-1"
              min={0}
              max={FULL}
              step={100}
              value={value.rollout ?? FULL}
              getAriaLabel={() => t("flags.rollout_of", { label })}
              onValueChange={(v) => onChange({ ...value, rollout: Array.isArray(v) ? v[0] : v })}
            />
            <PercentInput
              label={t("flags.rollout_percent_of", { label })}
              units={value.rollout ?? FULL}
              onChange={(r) => onChange({ ...value, rollout: r })}
            />
          </div>
          <p className="text-muted-foreground text-xs">{t("flags.rollout_help")}</p>
          <fieldset className="flex flex-col gap-2">
            <legend className="mb-1 text-sm">{t("flags.split")}</legend>
            {split.length > 0 && <SplitBar split={split} variants={variants} />}
            {variants.map((v) => (
              <div key={v} className="flex items-center gap-4">
                <span className="w-24 shrink-0 truncate text-mono" title={v}>
                  {v}
                </span>
                <PercentInput
                  label={t("flags.weight_of", { variant: v, label })}
                  units={weight(v)}
                  onChange={(w) => setWeight(v, w)}
                />
              </div>
            ))}
            <div className="flex items-center gap-3 text-sm">
              <span
                className={total === FULL ? "text-muted-foreground" : "text-destructive-foreground"}
                role={total === FULL ? undefined : "alert"}
              >
                {t("flags.split_total", { total: formatPercent(total) })}
              </span>
              <Button
                size="xs"
                variant="outline"
                onClick={() => onChange({ ...value, split: evenSplit(variants) })}
              >
                {t("flags.split_even")}
              </Button>
            </div>
          </fieldset>
        </div>
      )}
    </div>
  );
}
