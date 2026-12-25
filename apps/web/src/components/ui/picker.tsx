"use client";

// The one picker (DESIGN.md "Pickers"): labels, tags, members, environments, any single or multi select over a known
// list. It opens with the filter focused (type to filter, arrows move, Enter toggles, Esc closes); the selected
// options are grouped on top WHEN IT OPENS, and toggling while it is open never moves a row (they regroup on the next
// open, both ways). Built on Base UI's Combobox with the input inside the popup.
import { Combobox } from "@base-ui/react/combobox";
import { CheckIcon, ChevronsUpDownIcon, SearchIcon } from "lucide-react";
import type * as React from "react";
import { useState } from "react";
import { selectTriggerIconClassName, selectTriggerVariants } from "@/components/ui/select";
import { t } from "@/lib/i18n";
import { cn, popupMotion } from "@/lib/utils";

export interface PickerOption {
  value: string;
  label: string;
  /** a muted second text on the right (an email, a key) */
  hint?: string;
  disabled?: boolean;
  /** a group heading: options sharing it are listed under it, groups in the order they first appear */
  group?: string;
  /** the trigger's text for this option once selected (default: `label`) */
  short?: string;
  /** a leading icon (an entity's icon, owner item 3n): before the label, and in the trigger of a single pick */
  icon?: React.ReactNode;
}

/** The values in display order: the selected options first, each part in option order. */
export function pickerOrder(
  options: readonly PickerOption[],
  selected: readonly string[],
): string[] {
  const on = new Set(selected);
  return [
    ...options.filter((o) => on.has(o.value)),
    ...options.filter((o) => !on.has(o.value)),
  ].map((o) => o.value);
}

/** The options in a frozen `order`; options added since it was taken go last, removed ones drop out. */
export function applyOrder(options: readonly PickerOption[], order: readonly string[]): PickerOption[] {
  const by = new Map(options.map((o) => [o.value, o]));
  const known = new Set(order);
  return [
    ...order.flatMap((v) => by.get(v) ?? []),
    ...options.filter((o) => !known.has(o.value)),
  ];
}

interface PickerCommon {
  options: PickerOption[];
  /** the accessible name of the trigger and the popup */
  label: string;
  /** shown on the trigger while nothing is selected */
  placeholder?: string;
  /** the filter input's placeholder */
  searchPlaceholder?: string;
  /** shown when the filter matches nothing */
  empty?: string;
  /** the filter text as it changes: a caller with more options than it loaded asks the server for the matches */
  onSearch?: (query: string) => void;
  disabled?: boolean;
  size?: "sm" | "default" | "lg";
  className?: string;
  id?: string;
  /** the trigger shows the selected labels as chips */
  chips?: boolean;
}

export type PickerProps = PickerCommon &
  (
    | { multiple?: false; value: string | null; onChange: (value: string | null) => void }
    | { multiple: true; value: string[]; onChange: (value: string[]) => void; max?: number }
  );

export function Picker(props: PickerProps): React.ReactElement {
  const {
    options,
    label,
    placeholder,
    searchPlaceholder,
    empty,
    disabled,
    size,
    className,
    id,
    chips,
    onSearch,
  } = props;
  const selected = props.multiple ? props.value : props.value == null ? [] : [props.value];
  const [order, setOrder] = useState<string[]>(() => pickerOrder(options, selected));
  const shown = applyOrder(options, order);
  const groups = options.some((o) => o.group) ? groupOf(shown) : null;
  const by = new Map(options.map((o) => [o.value, o]));
  const labelOf = (v: string) => by.get(v)?.short ?? by.get(v)?.label ?? v;
  const atMax = props.multiple && props.max != null && selected.length >= props.max;
  const summary =
    selected.length === 0
      ? placeholder
      : selected.length <= 2
        ? selected.map(labelOf).join(", ")
        : `${selected.slice(0, 2).map(labelOf).join(", ")} +${selected.length - 2}`;

  const item = (v: string) => {
    const o = by.get(v);
    const on = selected.includes(v);
    return (
      <Combobox.Item
        key={v}
        value={v}
        disabled={o?.disabled || (atMax && !on)}
        data-slot="picker-item"
        className="grid min-h-7 cursor-default grid-cols-[1rem_minmax(0,1fr)] items-center gap-2 rounded-sm px-2 py-1 text-sm outline-none data-disabled:pointer-events-none data-highlighted:bg-accent data-highlighted:text-accent-foreground data-disabled:opacity-64"
      >
        <Combobox.ItemIndicator className="col-start-1 flex">
          <CheckIcon aria-hidden className="size-4" />
        </Combobox.ItemIndicator>
        <span className="col-start-2 flex min-w-0 items-center gap-2">
          {o?.icon}
          <span className="max-w-full shrink-0 truncate">{o?.label ?? v}</span>
          {o?.hint && (
            <span className="ms-auto min-w-0 truncate text-meta text-muted-foreground">
              {o.hint}
            </span>
          )}
        </span>
      </Combobox.Item>
    );
  };

  return (
    <Combobox.Root
      items={groups ?? shown.map((o) => o.value)}
      multiple={props.multiple}
      value={props.value}
      onValueChange={(v: unknown) => {
        if (props.multiple) props.onChange((v as string[] | null) ?? []);
        else props.onChange((v as string | null) ?? null);
      }}
      onOpenChange={(open) => {
        // regroup only here: rows never move under the pointer while the picker is open
        if (open) setOrder(pickerOrder(options, selected));
      }}
      itemToStringLabel={(v: string) => by.get(v)?.label ?? v}
      filter={(v: string, query: string) => {
        const q = query.trim().toLowerCase();
        if (!q) return true;
        const o = by.get(v);
        return [o?.label, o?.hint, v].some((s) => s?.toLowerCase().includes(q));
      }}
      onInputValueChange={onSearch}
      disabled={disabled}
      autoHighlight
    >
      <Combobox.Trigger
        id={id}
        aria-label={summary && summary !== label ? `${label}: ${summary}` : label}
        data-slot="picker-trigger"
        className={cn(selectTriggerVariants({ size }), "min-w-0", className)}
      >
        {chips && selected.length > 0 ? (
          <span className="flex min-w-0 flex-1 items-center gap-1 overflow-hidden">
            {selected.slice(0, 2).map((v) => (
              <span key={v} className="truncate rounded-sm bg-muted px-1.5 text-xs leading-5">
                {labelOf(v)}
              </span>
            ))}
            {selected.length > 2 && (
              <span className="shrink-0 text-muted-foreground text-xs">+{selected.length - 2}</span>
            )}
          </span>
        ) : (
          <span
            className={cn(
              "flex min-w-0 flex-1 items-center gap-2",
              selected.length === 0 && "text-gray-600",
            )}
          >
            {selected.length === 1 && by.get(selected[0])?.icon}
            <span className="min-w-0 truncate">{summary}</span>
          </span>
        )}
        <ChevronsUpDownIcon className={selectTriggerIconClassName} />
      </Combobox.Trigger>
      <Combobox.Portal>
        <Combobox.Positioner align="start" sideOffset={4} className="z-50">
          <Combobox.Popup
            aria-label={label}
            data-slot="picker-popup"
            className={cn(
              popupMotion,
              "flex max-h-[min(var(--available-height),22rem)] w-(--anchor-width) min-w-56 max-w-80 flex-col overflow-hidden rounded-xl border border-popover-border bg-popover text-popover-foreground outline-none",
            )}
          >
            <div className="flex shrink-0 items-center gap-2 border-b px-2.5">
              <SearchIcon aria-hidden className="size-4 shrink-0 text-muted-foreground" />
              <Combobox.Input
                aria-label={searchPlaceholder ?? t("picker.filter")}
                placeholder={searchPlaceholder ?? t("picker.filter")}
                data-slot="picker-input"
                className="h-8 w-full min-w-0 bg-transparent text-sm outline-none placeholder:text-gray-600"
              />
            </div>
            <Combobox.Empty className="px-3 py-2 text-muted-foreground text-sm empty:hidden">
              {empty ?? t("picker.empty")}
            </Combobox.Empty>
            <Combobox.List className="min-h-0 overflow-y-auto overscroll-contain p-1 empty:hidden">
              {groups
                ? (g: { value: string; items: string[] }) => (
                    <Combobox.Group key={g.value} items={g.items}>
                      <Combobox.GroupLabel className="px-2 pt-2 pb-1 font-medium text-muted-foreground text-xs">
                        {g.value}
                      </Combobox.GroupLabel>
                      <Combobox.Collection>{item}</Combobox.Collection>
                    </Combobox.Group>
                  )
                : item}
            </Combobox.List>
          </Combobox.Popup>
        </Combobox.Positioner>
      </Combobox.Portal>
    </Combobox.Root>
  );
}

/** Options grouped by `group` in first-appearance order (Base UI's grouped `items`). */
function groupOf(options: readonly PickerOption[]): { value: string; items: string[] }[] {
  const by = new Map<string, string[]>();
  for (const o of options) {
    const g = o.group ?? "";
    by.set(g, [...(by.get(g) ?? []), o.value]);
  }
  return [...by].map(([value, items]) => ({ value, items }));
}
