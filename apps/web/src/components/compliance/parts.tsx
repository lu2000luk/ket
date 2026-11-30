// Shared bits of the compliance pages (06 §5, 08 §2.5): the masked-value placeholder (OD-26), option lists and the
// "all" filter choice.
import { StatusBadge } from "@/components/status-badge";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";

/** A value the server masked (null without `pii:read`): shown as masked, never as empty (06 §5.4.3). */
export function Masked() {
  return (
    <Tip label={t("compliance.masked_help")}>
      <span className="text-muted-foreground italic">{t("compliance.masked")}</span>
    </Tip>
  );
}

/** `value`, or the masked placeholder when the server withheld it. */
export function MaybeMasked({ value }: { value: string | null | undefined }) {
  return value == null ? <Masked /> : <span className="break-all font-mono text-xs">{value}</span>;
}

/** Select options whose labels are the values (enum codes the API documents). */
export const codes = (values: readonly string[]) => values.map((v) => ({ value: v, label: v }));

export const ALL = "all";

/** Filter options: "All" (or `allLabel`, e.g. "All statuses") then the codes. */
export const withAll = (values: readonly string[], allLabel = t("compliance.all")) => [
  { value: ALL, label: allLabel },
  ...codes(values),
];

/** An input value, without the "all" choice and empty strings. */
export const unlessAll = (v: string) => (v === ALL || v.trim() === "" ? undefined : v.trim());

export function StateBadge({ state }: { state: string | null | undefined }) {
  return <StatusBadge status={state} label={state ?? undefined} />;
}

export const PII_CLASSES = ["secret", "contact", "identifier"] as const;
export const PII_CONTEXTS = [
  "event_props",
  "crash",
  "breadcrumbs",
  "feedback",
  "ai_outbound",
] as const;
export const PII_ACTIONS = [
  "redact",
  "hash",
  "drop_property",
  "drop_event",
  "flag_only",
  "keep",
] as const;
