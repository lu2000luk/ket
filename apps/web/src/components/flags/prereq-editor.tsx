// Prerequisite flags (05 §4.4 step 4): this flag serves its off variant unless each listed flag serves one of the
// chosen variants. The server refuses cycles and chains deeper than 5.
import { Plus, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import type { EnvFlag, Prerequisite } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { Choice } from "./choice";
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
              <Choice
                label={t("flags.prereq_flag_of", { label })}
                className="max-w-xs"
                value={p.flag || null}
                options={others.map((f) => [f.key, f.name ? `${f.name} (${f.key})` : f.key])}
                onChange={(k) => set(i, { flag: k, variants: [] })}
              />
              <fieldset className="flex flex-wrap gap-3">
                <legend className="sr-only">{t("flags.prereq_variants_of", { label })}</legend>
                {(target?.variants ?? []).map((v) => (
                  <Label key={v.key} className="flex items-center gap-2 font-mono">
                    <Checkbox
                      checked={p.variants.includes(v.key)}
                      onCheckedChange={(c) =>
                        set(i, {
                          ...p,
                          variants: c
                            ? [...p.variants, v.key]
                            : p.variants.filter((x) => x !== v.key),
                        })
                      }
                    />
                    {v.key}
                  </Label>
                ))}
              </fieldset>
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
