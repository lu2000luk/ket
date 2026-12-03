// Small labelled controls the insight builders share, on coss ui (Select, Autocomplete, Input): every control has an
// accessible name, and suggestions never restrict what can be typed (event and property names are free text).

import { type ReactNode, useState } from "react";
import { EntityIcon, type IconSpec } from "@/components/icons/entity-icon";
import {
  Autocomplete,
  AutocompleteEmpty,
  AutocompleteInput,
  AutocompleteItem,
  AutocompleteList,
  AutocompletePopup,
} from "@/components/ui/autocomplete";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export interface Option<T extends string> {
  value: T;
  label: string;
  /** a leading icon (an entity's icon, owner item 3n), also in the trigger */
  icon?: ReactNode;
}

/** A labelled field: the visible label is above the control, or only for screen readers with `hideLabel`. */
export function Labelled({
  label,
  hideLabel,
  className,
  children,
}: {
  label: string;
  hideLabel?: boolean;
  className?: string;
  children: ReactNode;
}) {
  return (
    <div className={cn("flex min-w-0 flex-col gap-1", className)}>
      {!hideLabel && <span className="text-muted-foreground text-xs">{label}</span>}
      {children}
    </div>
  );
}

export function ChoiceField<T extends string>({
  label,
  value,
  options,
  onChange,
  hideLabel,
  className,
}: {
  label: string;
  value: T | undefined;
  options: Option<T>[];
  onChange: (v: T) => void;
  hideLabel?: boolean;
  className?: string;
}) {
  return (
    <Labelled label={label} hideLabel={hideLabel} className={className}>
      <Select
        items={options}
        value={value ?? null}
        onValueChange={(v) => v != null && onChange(v as T)}
      >
        {/* the trigger's own min-w-36 would overflow the narrow fixed widths of the builder rows */}
        <SelectTrigger size="sm" aria-label={label} className="min-w-0">
          {options.some((o) => o.icon) ? <SelectIconValue items={options} /> : <SelectValue />}
        </SelectTrigger>
        <SelectPopup>
          {options.map((o) => (
            <SelectItem key={o.value} value={o.value} icon={o.icon}>
              {o.label}
            </SelectItem>
          ))}
        </SelectPopup>
      </Select>
    </Labelled>
  );
}

/** Free text with suggestions (event names, property keys). */
export function SuggestField({
  label,
  value,
  items,
  onChange,
  placeholder,
  hideLabel,
  className,
  icons,
  itemLabel,
}: {
  label: string;
  value: string;
  items: string[];
  onChange: (v: string) => void;
  placeholder?: string;
  hideLabel?: boolean;
  className?: string;
  /** the items' entity icons (event definitions, owner item 3n): before each item and the chosen value */
  icons?: ReadonlyMap<string, IconSpec>;
  /** a display name for an item that is a token (`$any` → "Any event"); the value stays the token */
  itemLabel?: (item: string) => string | undefined;
}) {
  const icon = icons?.get(value);
  return (
    <Labelled label={label} hideLabel={hideLabel} className={className}>
      <Autocomplete items={items} value={value} onValueChange={(v) => onChange(v)}>
        <AutocompleteInput
          size="sm"
          aria-label={label}
          placeholder={placeholder}
          startAddon={icon ? <EntityIcon icon={icon} size={16} /> : undefined}
        />
        <AutocompletePopup>
          <AutocompleteEmpty>{t("insights.no_suggestions")}</AutocompleteEmpty>
          <AutocompleteList>
            {(item: string) => (
              <AutocompleteItem key={item} value={item}>
                {icons && <EntityIcon icon={icons.get(item)} kind="event" size={16} />}
                {itemLabel?.(item) ? (
                  <span className="text-xs">{itemLabel(item)}</span>
                ) : (
                  <span className="font-mono text-xs">{item}</span>
                )}
              </AutocompleteItem>
            )}
          </AutocompleteList>
        </AutocompletePopup>
      </Autocomplete>
    </Labelled>
  );
}

export function TextField({
  label,
  value,
  onChange,
  placeholder,
  hideLabel,
  className,
  type = "text",
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  placeholder?: string;
  hideLabel?: boolean;
  className?: string;
  type?: "text" | "date" | "datetime-local";
}) {
  // while focused the input shows what was typed, not `value`: callers parse the text (lists, numbers), so
  // re-deriving it from the parsed value would erase a trailing "," or "."
  const [draft, setDraft] = useState<string | null>(null);
  return (
    <Labelled label={label} hideLabel={hideLabel} className={className}>
      <Input
        size="sm"
        type={type}
        aria-label={label}
        value={draft ?? value}
        placeholder={placeholder}
        onChange={(e) => {
          setDraft(e.target.value);
          onChange(e.target.value);
        }}
        onBlur={() => setDraft(null)}
      />
    </Labelled>
  );
}

/** An integer input; empty means "not set" (`undefined`). */
export function NumberField({
  label,
  value,
  onChange,
  min,
  max,
  step,
  placeholder,
  hideLabel,
  className,
}: {
  label: string;
  value: number | null | undefined;
  placeholder?: string;
  onChange: (v: number | undefined) => void;
  min?: number;
  max?: number;
  step?: number;
  hideLabel?: boolean;
  className?: string;
}) {
  return (
    <Labelled label={label} hideLabel={hideLabel} className={className}>
      <Input
        size="sm"
        type="number"
        aria-label={label}
        min={min}
        max={max}
        step={step}
        placeholder={placeholder}
        value={value ?? ""}
        onChange={(e) => onChange(e.target.value === "" ? undefined : Number(e.target.value))}
      />
    </Labelled>
  );
}

/** A labelled checkbox-like switch row. */
export function ToggleRow({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Label className="flex items-center gap-2 font-normal text-sm">
      {children}
      <span aria-hidden>{label}</span>
    </Label>
  );
}
