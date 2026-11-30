// A labelled coss Select over `[value, label]` pairs, the one select shape the flag screens need.
import type { ReactNode } from "react";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";

export function Choice<T extends string>({
  label,
  value,
  options,
  onChange,
  disabled,
  className,
  iconOf,
  placeholder,
}: {
  label: string;
  value: T | null;
  options: [T, string][];
  onChange: (v: T) => void;
  disabled?: boolean;
  className?: string;
  /** a leading icon or logo per value (DESIGN.md "Selects") */
  iconOf?: (v: T) => ReactNode;
  /** shown while nothing is picked */
  placeholder?: string;
}) {
  const items = options.map(([v, l]) => ({ value: v, label: l, icon: iconOf?.(v) }));
  return (
    <Select
      items={items}
      value={value}
      onValueChange={(v) => v !== null && onChange(v as T)}
      disabled={disabled}
    >
      <SelectTrigger aria-label={label} className={className}>
        {iconOf && value !== null ? (
          <SelectIconValue items={items} />
        ) : (
          <SelectValue placeholder={placeholder} />
        )}
      </SelectTrigger>
      <SelectPopup>
        {items.map((i) => (
          <SelectItem key={i.value} value={i.value} icon={i.icon}>
            {i.label}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}
