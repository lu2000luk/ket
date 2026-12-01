// Prerequisite flags (05 §4.4 step 4): this flag serves its off variant unless each listed flag serves one of the
// chosen variants. The server refuses cycles and chains deeper than 5.

import { Plus, Trash2 } from "lucide-react";
import { EntityIcon } from "@/components/icons/entity-icon";
import { Button } from "@/components/ui/button";
import { Picker } from "@/components/ui/picker";
import type { EnvFlag, Prerequisite } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { useRowFocus } from "./rule-editor";

export function PrereqEditor({
  flagKey,
  flags,
  value,
  onChange,
}: {
  flagKey: string;
  /** the env's other live flags */
  flags: EnvFlag[];
  value: Prerequisite[];
  onChange: (p: Prerequisite[]) => void;
}) {
  const others = flags.filter((f) => f.key !== flagKey && !f.archived_at);
  const rows = useRowFocus<HTMLDivElement>(value.length);
  const set = (i: number, p: Prerequisite) => onChange(value.map((x, j) => (j === i ? p : x)));

  return (
    <div className="flex flex-col gap-3">
      {value.length === 0 && (
        <p className="text-muted-foreground text-sm">{t("flags.no_prereqs")}</p>
      )}
      <div ref={rows.list} className="flex flex-col gap-3">
        {value.map((p, i) => {
          const label = t("flags.prereq_n", { n: i + 1 });
          const target = others.find((f) => f.key === p.flag);
          return (
            <div
              // biome-ignore lint/suspicious/noArrayIndexKey: two rows may name the same flag; a flag-based key would remount the row (and drop focus) when its flag is picked
              key={i}
              className="flex min-w-0 flex-wrap items-center gap-3 rounded-lg border p-3"
            >
              <Picker
                label={t("flags.prereq_flag_of", { label })}
                className="w-auto max-w-xs"
                value={p.flag || null}
                options={others.map((f) => ({
                  value: f.key,
                  label: f.name || f.key,
                  hint: f.name ? f.key : undefined,
                  icon: <EntityIcon icon={f.icon} kind="flag" />,
                }))}
                onChange={(k) => k != null && set(i, { flag: k, variants: [] })}
              />
              {target && (
                <Picker
                  multiple
                  label={t("flags.prereq_variants_of", { label })}
                  placeholder={t("flags.prereq_variants")}
                  className="w-auto max-w-xs"
                  options={target.variants.map((v) => ({ value: v.key, label: v.key }))}
                  value={p.variants}
                  onChange={(variants) => set(i, { ...p, variants })}
                />
              )}
              <Button
                size="icon-sm"
                variant="ghost"
                className="ms-auto"
                aria-label={t("flags.prereq_remove", { label })}
                onClick={() => {
                  rows.focus("add");
                  onChange(value.filter((_, j) => j !== i));
                }}
              >
                <Trash2 aria-hidden />
              </Button>
            </div>
          );
        })}
      </div>
      <div>
        <Button
          ref={rows.add}
          variant="outline"
          disabled={others.length === 0 || value.length >= 10}
          onClick={() => {
            rows.focus("row");
            onChange([...value, { flag: "", variants: [] }]);
          }}
        >
          <Plus aria-hidden />
          {t("flags.add_prereq")}
        </Button>
      </div>
    </div>
  );
}
