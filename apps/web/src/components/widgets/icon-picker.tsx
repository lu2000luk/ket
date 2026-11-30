// An emoji / icon picker for the widget studio: a 32 square trigger showing the current icon (the widget's built-in
// icon names render as their emoji), a popover with a grid of common emoji, "None", and a field for any other emoji.
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { ICONS } from "@/lib/widgets";

/** The widget's built-in icon names (`@ket/ui` `iconOf`). */
const NAMED: Record<string, string> = {
  "thumbs-up": "👍",
  "thumbs-down": "👎",
  smile: "🙂",
  meh: "😐",
  frown: "🙁",
  heart: "❤️",
  star: "⭐",
};

/** What the widget draws for an icon value: a named icon's emoji, an emoji as is, nothing for an unknown name. */
export const iconGlyph = (i: string | null | undefined): string =>
  !i ? "" : (NAMED[i] ?? (/^[a-z0-9-]+$/.test(i) ? "" : i));

export function IconPicker({
  value,
  onChange,
  label,
  disabled,
  className,
}: {
  value: string | null | undefined;
  onChange: (icon: string | null) => void;
  label: string;
  disabled?: boolean;
  className?: string;
}) {
  const [open, setOpen] = useState(false);
  const [custom, setCustom] = useState("");
  const pick = (v: string | null) => {
    onChange(v);
    setOpen(false);
  };
  const glyph = iconGlyph(value);
  return (
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger
        disabled={disabled}
        render={
          <Button
            variant="outline"
            size="icon"
            aria-label={label}
            tooltip={false}
            className={cn("text-base", className)}
          />
        }
      >
        {glyph || <span className="text-muted-foreground text-xs">—</span>}
      </PopoverTrigger>
      <PopoverPopup className="w-72" align="start">
        <div className="flex flex-col gap-3">
          <div role="group" aria-label={label} className="grid grid-cols-8 gap-1">
            {ICONS.map((e) => (
              <button
                key={e}
                type="button"
                aria-pressed={glyph === e}
                aria-label={e}
                className="flex size-7 items-center justify-center rounded-lg text-base outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring aria-pressed:bg-brand-subtle"
                onClick={() => pick(e)}
              >
                {e}
              </button>
            ))}
          </div>
          <form
            className="flex gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              const v = custom.trim();
              if (v) pick([...v].slice(0, 16).join(""));
            }}
          >
            <Input
              aria-label={t("widgets.icon_other")}
              placeholder={t("widgets.icon_other")}
              value={custom}
              maxLength={16}
              onChange={(e) => setCustom(e.target.value)}
            />
            <Button type="submit" variant="outline" disabled={!custom.trim()}>
              {t("widgets.use")}
            </Button>
          </form>
          {value && (
            <Button variant="ghost" size="sm" className="self-start" onClick={() => pick(null)}>
              {t("widgets.icon_none")}
            </Button>
          )}
        </div>
      </PopoverPopup>
    </Popover>
  );
}
