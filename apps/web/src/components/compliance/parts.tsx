// Shared bits of the compliance pages (06 §5, 08 §2.5): the masked-value placeholder (OD-26), option lists and the
// "all" filter choice.
import { Badge } from "@/components/ui/badge";
import { t } from "@/lib/i18n";

/** A value the server masked (null without `pii:read`): shown as masked, never as empty (06 §5.4.3). */
export function Masked() {
  return (
    <span className="text-muted-foreground italic" title={t("compliance.masked_help")}>
      {t("compliance.masked")}
    </span>
  );
}

/** `value`, or the masked placeholder when the server withheld it. */
export function MaybeMasked({ value }: { value: string | null | undefined }) {
  return value == null ? <Masked /> : <span className="break-all font-mono text-xs">{value}</span>;
}

/** Select options whose labels are the values (enum codes the API documents). */
export const codes = (values: readonly string[]) => values.map((v) => ({ value: v, label: v }));

export const ALL = "all";

/** Filter options: "All" then the codes. */
export const withAll = (values: readonly string[]) => [
  { value: ALL, label: t("compliance.all") },
  ...codes(values),
];

/** An input value, without the "all" choice and empty strings. */
export const unlessAll = (v: string) => (v === ALL || v.trim() === "" ? undefined : v.trim());

export function StateBadge({ state }: { state: string | null | undefined }) {
  const v =
    state === "done" || state === "complete" || state === "ok" || state === "active"
      ? "success"
      : state === "failed" || state === "mismatch" || state === "chain_broken"
        ? "error"
        : state === "canceled" || state === "skipped" || state === "destroyed"
          ? "secondary"
          : state === "missing" || state === "retired"
            ? "warning"
            : "outline";
  // text, not color alone (08 §2.11)
  return <Badge variant={v}>{state ?? "—"}</Badge>;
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
