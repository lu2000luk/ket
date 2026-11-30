// A short ordered list of keys as chips (the feedback kinds): type and press Enter to add (the key is derived from
// what was typed), drag a chip or focus it and use Left/Right to reorder, Backspace/Delete or × to remove.
import { X } from "lucide-react";
import { useState } from "react";
import { Input } from "@/components/ui/input";
import { useReorder } from "@/components/widgets/reorder";
import { t } from "@/lib/i18n";
import { valueFromLabel } from "@/lib/widgets";

export function ChipList({
  value,
  onChange,
  label,
  labelOf = (v) => v,
  min = 1,
  max = 20,
  disabled,
}: {
  value: string[];
  onChange: (next: string[]) => void;
  label: string;
  labelOf?: (v: string) => string;
  min?: number;
  max?: number;
  disabled?: boolean;
}) {
  const [draft, setDraft] = useState("");
  const reorder = useReorder(value, onChange, "x");
  const key = valueFromLabel(draft);
  const dup = !!key && value.includes(key);
  const remove = (i: number, root: Element | null) => {
    if (value.length <= min) return;
    onChange(value.filter((_, j) => j !== i));
    requestAnimationFrame(() =>
      root
        ?.querySelectorAll<HTMLElement>("[data-reorder-handle]")
        [Math.max(0, i - 1)]?.focus(),
    );
  };
  return (
    <div role="group" aria-label={label} className="flex flex-col gap-2">
      <ul className="flex flex-wrap gap-1.5" data-reorder="">
        {value.map((v, i) => (
          <li
            key={v}
            {...reorder.item(i)}
            className="flex h-7 items-center rounded-lg border bg-background ps-2.5 pe-1 text-sm data-dragging:opacity-50 data-over:border-brand"
          >
            <button
              type="button"
              {...(disabled ? {} : reorder.handle(i))}
              aria-label={t("widgets.chip", { label: labelOf(v), key: v })}
              className="cursor-grab rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing disabled:cursor-default"
              disabled={disabled}
              onKeyDown={(e) => {
                if (e.key === "Backspace" || e.key === "Delete") {
                  e.preventDefault();
                  remove(i, e.currentTarget.closest("[data-reorder]"));
                } else reorder.handle(i).onKeyDown(e);
              }}
            >
              {labelOf(v)}
              {labelOf(v) !== v && (
                <span className="ms-1.5 font-mono text-muted-foreground text-xs">{v}</span>
              )}
            </button>
            {!disabled && value.length > min && (
              <button
                type="button"
                aria-label={t("widgets.remove_chip", { label: labelOf(v) })}
                className="ms-1 flex size-5 items-center justify-center rounded-sm text-muted-foreground outline-none hover:bg-accent hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                onClick={(e) => remove(i, e.currentTarget.closest("[data-reorder]"))}
              >
                <X className="size-3.5" aria-hidden />
              </button>
            )}
          </li>
        ))}
      </ul>
      {reorder.status}
      {!disabled && value.length < max && (
        <div className="flex flex-col gap-1">
          <Input
            aria-label={t("widgets.add_chip", { label })}
            placeholder={t("widgets.add_chip_placeholder")}
            value={draft}
            maxLength={40}
            aria-invalid={dup || undefined}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if (e.key !== "Enter" && e.key !== ",") return;
              e.preventDefault();
              if (!key || dup) return;
              onChange([...value, key]);
              setDraft("");
            }}
          />
          {draft && (
            <p className="text-meta text-muted-foreground">
              {dup ? (
                t("widgets.chip_dup", { key })
              ) : key ? (
                <>
                  {t("widgets.chip_adds")} <span className="font-mono">{key}</span>
                </>
              ) : (
                t("widgets.chip_bad")
              )}
            </p>
          )}
        </div>
      )}
    </div>
  );
}
