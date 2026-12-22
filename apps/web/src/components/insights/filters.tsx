// <PropertyFilter> rows (08 §2.1 "Filter builder"): scope, property (or group type / cohort), operator and value.
// Lists (`in`, `nin`, `between`) are typed comma-separated; numbers stay numbers so `gt 5` compares numerically.
import { Plus, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Picker } from "@/components/ui/picker";
import { Tip } from "@/components/ui/tooltip";
import { type MessageKey, t } from "@/lib/i18n";
import { LIST_OPS, NO_VALUE_OPS, OPS, SCOPES } from "@/lib/insights/ast";
import type { InsightFilter } from "@/lib/insights/types";
import { cn } from "@/lib/utils";
import { ChoiceField, Labelled, SuggestField, TextField } from "./fields";
import type { Vocab } from "./vocab";

/** A number only when it round-trips ("007", "1." and ids above 2^53 stay strings). */
export const scalar = (s: string): string | number => {
  const v = s.trim();
  return v !== "" && String(Number(v)) === v ? Number(v) : v;
};

/** The text a filter value is edited as. */
export function valueText(v: unknown): string {
  if (Array.isArray(v)) return v.join(", ");
  return v == null ? "" : String(v);
}

export function parseValue(op: string, text: string): unknown {
  if (NO_VALUE_OPS.has(op)) return undefined;
  if (LIST_OPS.has(op))
    return text
      .split(",")
      .map((x) => x.trim())
      .filter(Boolean)
      .map(scalar);
  return scalar(text);
}

function FilterRow({
  filter,
  vocab,
  onChange,
  onRemove,
  n,
}: {
  filter: InsightFilter;
  vocab: Vocab;
  onChange: (f: InsightFilter) => void;
  onRemove: () => void;
  n: number;
}) {
  const scope = filter.scope;
  return (
    <li className="flex flex-wrap items-end gap-2 rounded-md border p-2">
      <ChoiceField
        label={t("filter.scope")}
        value={scope}
        options={SCOPES.map((s) => ({ value: s, label: t(`filter.scope.${s}` as MessageKey) }))}
        onChange={(s) =>
          onChange(
            s === "cohort"
              ? { scope: s, op: "in", value: vocab.cohorts[0]?.id ?? "" }
              : { ...filter, scope: s, ...(s === "group" ? {} : { group_type: undefined }) },
          )
        }
        className="w-28"
      />
      {scope === "cohort" ? (
        <>
          <ChoiceField
            label={t("filter.op")}
            value={filter.op === "nin" ? "nin" : "in"}
            options={[
              { value: "in", label: t("filter.op.in_cohort") },
              { value: "nin", label: t("filter.op.not_in_cohort") },
            ]}
            onChange={(op) => onChange({ ...filter, op })}
            className="w-36"
          />
          {vocab.cohorts.length ? (
            <Labelled label={t("filter.cohort")} className="w-48">
              <Picker
                label={t("filter.cohort")}
                size="sm"
                value={filter.value == null || filter.value === "" ? null : String(filter.value)}
                options={vocab.cohorts.map((c) => ({ value: c.id, label: c.name }))}
                onChange={(value) => value != null && onChange({ ...filter, value })}
              />
            </Labelled>
          ) : (
            <TextField
              label={t("filter.cohort")}
              value={valueText(filter.value)}
              placeholder="coh_…"
              onChange={(value) => onChange({ ...filter, value })}
              className="w-48"
            />
          )}
        </>
      ) : (
        <>
          {scope === "group" && (
            <SuggestField
              label={t("filter.group_type")}
              value={filter.group_type ?? ""}
              items={vocab.groupTypes}
              onChange={(group_type) => onChange({ ...filter, group_type })}
              className="w-32"
            />
          )}
          <SuggestField
            label={t("filter.prop")}
            value={filter.prop ?? ""}
            items={vocab.props}
            onChange={(prop) => onChange({ ...filter, prop })}
            className="w-44"
          />
          <ChoiceField
            label={t("filter.op")}
            value={filter.op}
            options={OPS.map((o) => ({ value: o, label: t(`filter.op.${o}` as MessageKey) }))}
            onChange={(op) =>
              onChange({ ...filter, op, value: parseValue(op, valueText(filter.value)) })
            }
            className="w-36"
          />
          {!NO_VALUE_OPS.has(filter.op) && (
            <TextField
              label={t("filter.value")}
              value={valueText(filter.value)}
              placeholder={LIST_OPS.has(filter.op) ? t("filter.list_hint") : undefined}
              onChange={(text) => onChange({ ...filter, value: parseValue(filter.op, text) })}
              className="w-44"
            />
          )}
        </>
      )}
      <Button
        variant="ghost"
        size="icon-sm"
        aria-label={t("filter.remove", { n })}
        onClick={onRemove}
      >
        <X aria-hidden />
      </Button>
    </li>
  );
}

export function FilterList({
  filters,
  vocab,
  onChange,
  label,
  off,
}: {
  filters: InsightFilter[] | null | undefined;
  vocab: Vocab;
  onChange: (f: InsightFilter[]) => void;
  label: string;
  /** disabled, with the reason */
  off?: string;
}) {
  const list = filters ?? [];
  const add = (
    <Button
      variant="outline"
      size="xs"
      className="self-start"
      disabled={!!off}
      onClick={() => onChange([...list, { scope: "event", prop: "", op: "eq", value: "" }])}
    >
      <Plus aria-hidden />
      {t("filter.add_named", { what: label })}
    </Button>
  );
  return (
    <div className="flex flex-col gap-2">
      {list.length > 0 && (
        <ul
          className={cn("flex flex-col gap-2", off && "opacity-64")}
          aria-label={label}
          inert={!!off}
        >
          {list.map((f, i) => (
            <FilterRow
              // filters have no ids; their position is their identity while editing
              // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
              key={i}
              n={i + 1}
              filter={f}
              vocab={vocab}
              onChange={(nf) => onChange(list.map((x, j) => (j === i ? nf : x)))}
              onRemove={() => onChange(list.filter((_, j) => j !== i))}
            />
          ))}
        </ul>
      )}
      {off ? (
        <Tip label={off}>
          <span className="self-start">
            {add}
            <span className="sr-only">{off}</span>
          </span>
        </Tip>
      ) : (
        add
      )}
    </div>
  );
}
