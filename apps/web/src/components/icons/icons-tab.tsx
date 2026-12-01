// The picker's Icons tab (owner item 3n): every Lucide icon by name, in a theme color (a lazy chunk with the set).
import { Clock, Shuffle } from "lucide-react";
import { useMemo, useState } from "react";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Tip } from "@/components/ui/tooltip";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { ICON_COLORS, type IconInput, type IconSpec } from "./entity-icon";
import { type GridSection, IconGrid } from "./icon-grid";
import { LUCIDE, LUCIDE_NAMES } from "./lucide-set";
import { searchIcons } from "./picker-model";

const COLORS = [null, ...Object.keys(ICON_COLORS)];

export default function IconsTab({
  recent,
  current,
  onPick,
}: {
  recent: IconSpec[];
  current: IconSpec | null;
  onPick: (icon: IconInput) => void;
}) {
  const [query, setQuery] = useState("");
  const [color, setColor] = useState<string | null>(current?.color ?? null);
  const q = query.trim();
  const sections = useMemo<GridSection<string>[]>(() => {
    if (q) return [{ id: "results", label: "", cells: searchIcons(LUCIDE_NAMES, q) }];
    const mine = recent.filter((r) => r.type === "icon" && LUCIDE.has(r.value)).map((r) => r.value);
    return [
      { id: "recent", label: t("icons.recent"), icon: Clock, cells: mine },
      { id: "all", label: mine.length ? t("icons.icons") : "", cells: LUCIDE_NAMES },
    ];
  }, [q, recent]);
  // no color = the text color: the key is left out (the Op takes only a token)
  const spec = (value: string, c: string | null): IconSpec => ({
    type: "icon",
    value,
    ...(c ? { color: c } : {}),
  });
  const pick = (name: string) => onPick(spec(name, color));
  const tone = ICON_COLORS[color ?? ""] ?? "text-foreground";
  return (
    <IconGrid
      label={t("icons.icons")}
      sections={sections}
      query={query}
      onQuery={setQuery}
      bar={false}
      cellKey={(n) => n}
      cellLabel={(n) => n.replaceAll("-", " ")}
      renderCell={(n) => {
        const Icon = LUCIDE.get(n);
        return Icon ? <Icon aria-hidden className={cn("size-[18px]", tone)} /> : null;
      }}
      onPick={pick}
      tools={
        <>
          <Button
            variant="outline"
            size="icon"
            aria-label={t("icons.random")}
            onClick={() => {
              const pool = sections.flatMap((s) => s.cells);
              if (pool.length) pick(pool[Math.floor(Math.random() * pool.length)]);
            }}
          >
            <Shuffle aria-hidden />
          </Button>
          <ColorPicker
            color={color}
            onColor={(c) => {
              setColor(c);
              // the current icon takes the new color at once
              if (current) onPick(spec(current.value, c));
            }}
          />
        </>
      }
    />
  );
}

/** "Default", or the token's name ("Brand", "Color 3", "Success"). */
export function colorName(c: string | null): string {
  if (!c) return t("icons.color_default");
  const n = c.startsWith("chart-") ? `color ${c.slice(6)}` : c;
  return n[0].toUpperCase() + n.slice(1);
}

function ColorPicker({
  color,
  onColor,
}: {
  color: string | null;
  onColor: (color: string | null) => void;
}) {
  const [open, setOpen] = useState(false);
  return (
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger
        render={
          <Button
            variant="outline"
            size="icon"
            aria-label={`${t("icons.color")}: ${colorName(color)}`}
          />
        }
      >
        <Swatch color={color} />
      </PopoverTrigger>
      <PopoverPopup align="end" className="[&_[data-slot=popover-viewport]]:p-1.5">
        <div role="radiogroup" aria-label={t("icons.color")} className="grid grid-cols-8 gap-1">
          {COLORS.map((c) => (
            <Tip key={c ?? "default"} label={colorName(c)}>
              {/* biome-ignore lint/a11y/useSemanticElements: a swatch grid, one radio per color */}
              <button
                type="button"
                role="radio"
                aria-checked={c === color}
                aria-label={colorName(c)}
                onClick={() => {
                  onColor(c);
                  setOpen(false);
                }}
                className="flex size-7 items-center justify-center rounded-md outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring aria-checked:bg-accent"
              >
                <Swatch color={c} />
              </button>
            </Tip>
          ))}
        </div>
      </PopoverPopup>
    </Popover>
  );
}

function Swatch({ color }: { color: string | null }) {
  return (
    <span
      aria-hidden
      className={cn(
        "size-4 rounded-full bg-current ring-1 ring-foreground/10 ring-inset",
        ICON_COLORS[color ?? ""] ?? "text-foreground",
      )}
    />
  );
}
