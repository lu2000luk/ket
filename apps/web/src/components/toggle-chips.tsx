// Any of a few fixed options (signals, data kinds): one press each, all visible; the plus of an option turns into a
// check when it is chosen. Both take the same room, so choosing never moves the row. Lists that grow use the Picker.
import { Check, Plus } from "lucide-react";
import type { ReactNode } from "react";
import { cn } from "@/lib/utils";

export interface ChipOption {
  value: string;
  label: string;
  /** why it cannot be chosen */
  disabled?: string;
}

export function ToggleChips({
  label,
  options,
  value,
  onChange,
  disabled,
  end,
}: {
  label: string;
  options: ChipOption[];
  value: string[];
  onChange: (next: string[]) => void;
  disabled?: boolean;
  end?: ReactNode;
}) {
  return (
    <fieldset className="flex min-w-0 flex-col gap-2" disabled={disabled}>
      <legend className="mb-2 flex w-full items-center justify-between font-medium text-muted-foreground text-sm/4">
        {label}
        {end}
      </legend>
      <div className="flex flex-wrap gap-1.5">
        {options.map((o) => {
          const on = value.includes(o.value);
          return (
            <button
              key={o.value}
              type="button"
              aria-pressed={on}
              disabled={disabled || (!!o.disabled && !on)}
              title={o.disabled}
              // kept in option order, whatever the order they were pressed in
              onClick={() =>
                onChange(
                  options
                    .map((x) => x.value)
                    .filter((v) => (v === o.value ? !on : value.includes(v))),
                )
              }
              className={cn(
                "press inline-flex h-7 items-center gap-1 rounded-full border ps-2 pe-3 font-medium text-meta outline-none transition-colors focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-50",
                on
                  ? "border-foreground/20 bg-gray-200 text-foreground"
                  : "text-muted-foreground hover:bg-muted hover:text-foreground",
              )}
            >
              <span
                aria-hidden
                className="grid size-3.5 place-items-center *:col-start-1 *:row-start-1"
              >
                {[
                  { Icon: Check, shown: on },
                  { Icon: Plus, shown: !on },
                ].map(({ Icon, shown }) => (
                  <Icon
                    key={String(Icon === Check)}
                    className={cn(
                      "size-3.5 transition-[scale,opacity] spring-bouncy motion-reduce:transition-none",
                      shown ? "scale-100 opacity-100" : "scale-50 opacity-0",
                    )}
                  />
                ))}
              </span>
              {o.label}
            </button>
          );
        })}
      </div>
    </fieldset>
  );
}
