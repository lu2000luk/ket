// Filters (DESIGN.md "Filters"): chips with a visible active state, kept in the URL search (shareable, survives
// reloads, Back undoes), "Clear all", and the time-range picker at the top right.
import { useNavigate, useSearch } from "@tanstack/react-router";
import { CalendarRange, Check, ListFilter, X } from "lucide-react";
import { type ReactNode, useMemo } from "react";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { useRemembered } from "@/lib/sidebar";
import { cn, popIn } from "@/lib/utils";

type Search = Record<string, unknown>;

/** Reads and writes search params of the current route (replace: filter changes do not pile up history). */
export function useUrlSearch() {
  const search = useSearch({ strict: false }) as Search;
  const navigate = useNavigate();
  const set = (patch: Search) =>
    void navigate({
      to: ".",
      replace: true,
      search: ((prev: Search) => {
        const next = { ...prev, ...patch };
        for (const k of Object.keys(next))
          if (next[k] === undefined || next[k] === "") delete next[k];
        return next;
      }) as never,
    });
  return { search, set };
}

/** One URL-synced filter value (`undefined` when unset). */
export function useUrlFilter(key: string): [string | undefined, (v: string | undefined) => void] {
  const { search, set } = useUrlSearch();
  const v = search[key];
  return [v === undefined || v === null ? undefined : String(v), (value) => set({ [key]: value })];
}

export interface FilterOption {
  value: string;
  label: string;
}

export interface FilterDef {
  /** the search param */
  key: string;
  label: string;
  options: FilterOption[];
}

export function FilterBar({
  filters,
  children,
  end,
  className,
}: {
  filters: FilterDef[];
  /** more controls after the chips (a search box) */
  children?: ReactNode;
  /** the right side: the time-range picker, view options */
  end?: ReactNode;
  className?: string;
}) {
  const { search, set } = useUrlSearch();
  const active = filters.filter((f) => search[f.key] !== undefined && search[f.key] !== "");
  const inactive = filters.filter((f) => !active.includes(f));

  return (
    <div
      data-slot="filter-bar"
      className={cn("flex min-w-0 flex-wrap items-center gap-2", className)}
    >
      {active.map((f) => (
        <Chip key={f.key} f={f} value={String(search[f.key])} set={set} />
      ))}
      {inactive.length > 0 && (
        <Menu>
          <MenuTrigger render={<Button size="sm" variant="ghost" />}>
            <ListFilter aria-hidden />
            {t("filter.add")}
          </MenuTrigger>
          <MenuPopup align="start">
            <MenuGroup>
              <MenuGroupLabel>{t("filter.add")}</MenuGroupLabel>
              {inactive.map((f) => (
                <MenuSub key={f.key}>
                  <MenuSubTrigger>{f.label}</MenuSubTrigger>
                  <MenuSubPopup>
                    {f.options.map((o) => (
                      <MenuItem key={o.value} onClick={() => set({ [f.key]: o.value })}>
                        {o.label}
                      </MenuItem>
                    ))}
                  </MenuSubPopup>
                </MenuSub>
              ))}
            </MenuGroup>
          </MenuPopup>
        </Menu>
      )}
      {children}
      {active.length > 0 && (
        <Button
          size="sm"
          variant="ghost"
          className="text-muted-foreground"
          onClick={() => set(Object.fromEntries(active.map((f) => [f.key, undefined])))}
        >
          {t("filter.clear_all")}
        </Button>
      )}
      {end && <div className="ms-auto flex items-center gap-2">{end}</div>}
    </div>
  );
}

/** An active filter: "Label: value", its options and the ×. */
function Chip({
  f,
  value,
  set,
}: {
  f: FilterDef;
  value: string;
  set: ReturnType<typeof useUrlSearch>["set"];
}) {
  const found = f.options.find((o) => o.value === value)?.label;
  // the name it had last time, so that the bar does not wrap again when the options arrive
  const fresh = useMemo(() => (found === undefined ? undefined : [[value, found]]), [value, found]);
  const [last] = useRemembered(`chip:${f.key}`, fresh);
  const label = found ?? (last?.[0] === value ? last[1] : value);
  return (
    <span
      className={cn(
        "inline-flex h-7 max-w-full items-center rounded-md border border-brand/40 bg-brand-subtle text-body",
        popIn,
        "starting:scale-90",
      )}
    >
      <Menu>
        <MenuTrigger
          render={
            <button
              type="button"
              className="flex h-full min-w-0 items-center gap-1 rounded-s-md ps-2 pe-1 outline-none focus-visible:ring-2 focus-visible:ring-ring"
            />
          }
        >
          <span className="text-muted-foreground">{f.label}:</span>
          <span className="max-w-48 truncate font-medium">{label}</span>
        </MenuTrigger>
        <MenuPopup align="start">
          <MenuRadioGroup value={value} onValueChange={(v: string) => set({ [f.key]: v })}>
            {f.options.map((o) => (
              <MenuRadioItem key={o.value} value={o.value}>
                {o.label}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
      <Tip label={t("filter.remove_chip", { label: f.label })}>
        <button
          type="button"
          aria-label={t("filter.remove_chip", { label: f.label })}
          className="flex h-full items-center rounded-e-md px-1.5 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
          onClick={() => set({ [f.key]: undefined })}
        >
          <X aria-hidden className="size-3.5" />
        </button>
      </Tip>
    </span>
  );
}

/** An on/off filter in the bar ("Replayable", "All logs"): pressed looks like an active chip. */
export function ToggleChip({
  pressed,
  onPressedChange,
  children,
}: {
  pressed: boolean;
  onPressedChange: (pressed: boolean) => void;
  children: ReactNode;
}) {
  return (
    <Button
      size="sm"
      variant={pressed ? "outline" : "ghost"}
      aria-pressed={pressed}
      className={cn(pressed && "border-brand/40 bg-brand-subtle hover:bg-brand-subtle")}
      onClick={() => onPressedChange(!pressed)}
    >
      {children}
    </Button>
  );
}

/** Streams new rows while pressed; the dot pulses while it streams (not with reduced motion). */
export function LiveButton({
  live,
  onChange,
}: {
  live: boolean;
  onChange: (live: boolean) => void;
}) {
  return (
    <Button size="sm" variant="outline" aria-pressed={live} onClick={() => onChange(!live)}>
      <span aria-hidden className="relative flex size-2">
        {live && (
          <span className="absolute inline-flex size-full rounded-full bg-success opacity-75 motion-safe:animate-ping" />
        )}
        <span
          className={cn(
            "relative inline-flex size-2 rounded-full",
            live ? "bg-success" : "bg-muted-foreground/50",
          )}
        />
      </span>
      {t("filter.live")}
    </Button>
  );
}

// --- time range ------------------------------------------------------------------------------------------------

export const RANGES = ["1h", "24h", "7d", "30d", "90d"] as const;
export type Range = (typeof RANGES)[number];

const HOURS: Record<Range, number> = { "1h": 1, "24h": 24, "7d": 168, "30d": 720, "90d": 2160 };

export const isRange = (v: unknown): v is Range => RANGES.includes(v as Range);

/**
 * The window of a preset ending at `now`, the previous window of the same length (for deltas and the dashed
 * previous-period line) and the bucket interval that gives a readable number of points.
 */
export function rangeBounds(range: Range, now = Date.now()) {
  const ms = HOURS[range] * 3_600_000;
  const iso = (n: number) => new Date(n).toISOString();
  return {
    from: iso(now - ms),
    to: iso(now),
    prevFrom: iso(now - 2 * ms),
    prevTo: iso(now - ms),
    interval: (HOURS[range] <= 48 ? "hour" : "day") as "hour" | "day",
  };
}

/** The time-range preset in the URL (`?range=`), defaulting to `fallback`. */
export function useRange(fallback: Range = "7d"): [Range, (r: Range) => void] {
  const [v, set] = useUrlFilter("range");
  return [isRange(v) ? v : fallback, (r) => set(r === fallback ? undefined : r)];
}

export function TimeRangePicker({ fallback = "7d" }: { fallback?: Range }) {
  const [range, setRange] = useRange(fallback);
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            size="sm"
            variant="outline"
            aria-label={t("range.picker", { range: t(`range.${range}`) })}
          />
        }
      >
        <CalendarRange aria-hidden />
        {t(`range.${range}`)}
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuGroup>
          <MenuGroupLabel>{t("range.title")}</MenuGroupLabel>
          {RANGES.map((r) => (
            <MenuItem key={r} onClick={() => setRange(r)}>
              <Check aria-hidden className={cn("size-4", r !== range && "invisible")} />
              {t(`range.${r}`)}
            </MenuItem>
          ))}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}

// --- view options -----------------------------------------------------------------------------------------------

/** A compact "Label: value" menu for view options (sort, trend period) that sit at the right of a FilterBar. */
export function OptionMenu({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: string;
  options: FilterOption[];
  onChange: (value: string) => void;
}) {
  const current = options.find((o) => o.value === value)?.label ?? value;
  return (
    <Menu>
      <MenuTrigger
        render={<Button size="sm" variant="ghost" aria-label={`${label}: ${current}`} />}
      >
        <span className="text-muted-foreground">{label}:</span>
        <span className="font-medium">{current}</span>
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuGroup>
          <MenuGroupLabel>{label}</MenuGroupLabel>
          {options.map((o) => (
            <MenuItem key={o.value} onClick={() => onChange(o.value)}>
              <Check aria-hidden className={cn("size-4", o.value !== value && "invisible")} />
              {o.label}
            </MenuItem>
          ))}
        </MenuGroup>
      </MenuPopup>
    </Menu>
  );
}
