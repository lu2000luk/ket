// A labelled coss Select over `[value, label]` pairs, the one select shape the flag screens need.
import {
  Select,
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
  placeholder,
}: {
  label: string;
  value: T | null;
  options: [T, string][];
  onChange: (v: T) => void;
  disabled?: boolean;
  className?: string;
  /** shown while nothing is picked */
  placeholder?: string;
}) {
  const items = options.map(([v, l]) => ({ value: v, label: l }));
  return (
    <Select
      items={items}
      value={value}
      onValueChange={(v) => v !== null && onChange(v as T)}
      disabled={disabled}
    >
      <SelectTrigger aria-label={label} className={className}>
        <SelectValue placeholder={placeholder} />
      </SelectTrigger>
      <SelectPopup>
        {items.map((i) => (
          <SelectItem key={i.value} value={i.value}>
            {i.label}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}
