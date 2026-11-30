import { createFileRoute } from "@tanstack/react-router";
import { Check } from "lucide-react";
import { type CSSProperties, type ReactNode, useEffect, useId, useReducer, useState } from "react";
import { SettingsPage } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { Card, CardAction, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Slider } from "@/components/ui/slider";
import { t } from "@/lib/i18n";
import {
  activeSlot,
  applyPreset,
  DEFAULTS,
  type Density,
  getDensity,
  getTheme,
  getTriple,
  presetOf,
  type Slot,
  setDensity,
  setTheme,
  setTriple,
  type Theme,
} from "@/lib/theme";
import {
  derive,
  fromHex,
  isDark,
  type Lch,
  PRESETS,
  type Preset,
  sameTriple,
  toHex,
} from "@/lib/theme-derive";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/account/appearance")({ component: Appearance });

const PRESET_NAMES = Object.keys(PRESETS) as Preset[];
// each preset's tokens, for its swatch (derived once)
const PRESET_VARS = Object.fromEntries(
  PRESET_NAMES.map((p) => [p, derive(PRESETS[p]).vars]),
) as Record<Preset, Record<string, string>>;

function Choice<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: [T, ReactNode][];
  onChange: (v: T) => void;
}) {
  return (
    <Card>
      <CardHeader>
        <CardTitle>{label}</CardTitle>
      </CardHeader>
      <CardPanel>
        <RadioGroup
          aria-label={label}
          value={value}
          onValueChange={(v) => onChange(v as T)}
          className="grid grid-cols-[repeat(auto-fill,minmax(8rem,1fr))] gap-x-4 gap-y-2"
        >
          {options.map(([v, text]) => (
            <Label key={v} className="flex items-center gap-2">
              <Radio value={v} />
              {text}
            </Label>
          ))}
        </RadioGroup>
      </CardPanel>
    </Card>
  );
}

/** A color: the native picker plus its hex, which applies once it is a full `#rgb` or `#rrggbb`. */
function ColorField({
  label,
  value,
  onChange,
}: {
  label: string;
  value: Lch;
  onChange: (v: Lch) => void;
}) {
  const id = useId();
  const hex = toHex(value);
  const [text, setText] = useState(hex);
  // while the field is being typed in, a shorthand that already applied (#e54 of #e5484d) must not rewrite it
  useEffect(() => {
    if (document.activeElement?.id !== id) setText(hex);
  }, [hex, id]);
  const set = (s: string) => {
    const v = fromHex(s);
    if (v) onChange(v);
  };
  return (
    <div className="flex flex-col gap-2">
      <Label htmlFor={id}>{label}</Label>
      <div className="flex items-center gap-2">
        <input
          type="color"
          aria-label={t("appearance.picker", { name: label })}
          value={hex}
          onChange={(e) => set(e.target.value)}
          className="size-8 shrink-0 cursor-pointer rounded-lg border border-input bg-transparent p-0.5 outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background [&::-moz-color-swatch]:rounded-sm [&::-moz-color-swatch]:border-0 [&::-webkit-color-swatch-wrapper]:p-0 [&::-webkit-color-swatch]:rounded-sm [&::-webkit-color-swatch]:border-0"
        />
        <Input
          id={id}
          value={text}
          spellCheck={false}
          autoComplete="off"
          onChange={(e) => {
            setText(e.target.value);
            set(e.target.value);
          }}
          onBlur={() => setText(hex)}
          className="w-28 font-mono"
        />
      </div>
    </div>
  );
}

/** A small app frame drawn with the edited theme's tokens (decorative: the controls carry the meaning). */
function Preview({ vars }: { vars: Record<string, string> }) {
  return (
    <div
      aria-hidden
      data-testid="theme-preview"
      style={vars as CSSProperties}
      className="flex h-48 w-full overflow-hidden rounded-xl border border-gray-400 bg-frame"
    >
      <div className="flex w-16 shrink-0 flex-col gap-1 p-2">
        <span className="h-5 rounded-md bg-gray-400 px-1.5 py-2">
          <span className="block h-1 w-8 rounded-full bg-gray-1000" />
        </span>
        {[10, 7, 9].map((w) => (
          <span key={w} className="h-5 px-1.5 py-2">
            <span className="block h-1 rounded-full bg-gray-900" style={{ width: w * 4 }} />
          </span>
        ))}
      </div>
      <div className="my-1.5 me-1.5 flex min-w-0 flex-1 flex-col gap-1 rounded-lg border border-gray-400 bg-gray-100 p-3">
        <span className="truncate text-gray-1000 text-section">
          {t("appearance.preview_title")}
        </span>
        <span className="truncate text-gray-900 text-meta">
          {t("appearance.preview_secondary")}
        </span>
        <div className="mt-1 flex h-14 items-end gap-1 border-gray-400 border-b">
          {[60, 85, 45, 70, 30].map((h, i) => (
            <span
              key={h}
              className="flex-1 rounded-t-[2px]"
              style={{ height: `${h}%`, background: `var(--chart-${i + 1})` }}
            />
          ))}
        </div>
        <div className="mt-auto flex items-center gap-2">
          <span className="rounded-md bg-brand px-2 text-brand-foreground text-meta leading-6">
            {t("appearance.preview_button")}
          </span>
          <span className="h-6 min-w-0 flex-1 rounded-md border border-gray-600" />
          {["success", "warning", "destructive"].map((s) => (
            <span
              key={s}
              className="size-2 shrink-0 rounded-full"
              style={{ background: `var(--${s})` }}
            />
          ))}
        </div>
      </div>
    </div>
  );
}

function PresetTile({
  name,
  selected,
  onPick,
}: {
  name: Preset;
  selected: boolean;
  onPick: () => void;
}) {
  return (
    <button
      type="button"
      aria-pressed={selected}
      onClick={onPick}
      className="group flex flex-col gap-2 rounded-xl text-start outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background"
    >
      <span
        style={PRESET_VARS[name] as CSSProperties}
        className={cn(
          "flex h-14 overflow-hidden rounded-xl border border-gray-400 bg-frame ring-brand",
          selected && "ring-2 ring-offset-2 ring-offset-background",
        )}
      >
        <span className="w-5 shrink-0" />
        <span className="my-1.5 me-1.5 flex flex-1 flex-col justify-between rounded-md border border-gray-400 bg-gray-100 p-1.5">
          <span className="h-1 w-10 rounded-full bg-gray-1000" />
          <span className="h-1 w-6 rounded-full bg-gray-900" />
          <span className="h-2 w-5 rounded-[2px] bg-brand" />
        </span>
      </span>
      <span className="flex items-center gap-1.5 text-foreground">
        {t(`appearance.preset_${name}`)}
        {selected && <Check aria-hidden className="size-3.5 text-brand-text" />}
      </span>
    </button>
  );
}

function Appearance() {
  const [theme, setThemeState] = useState<Theme>(getTheme);
  const [density, setDensityState] = useState<Density>(getDensity);
  const [slot, setSlot] = useState<Slot>(() => activeSlot());
  // the triples live in storage (lib/theme); a change re-reads them
  const [, refresh] = useReducer((n: number) => n + 1, 0);
  const triple = getTriple(slot);
  const vars = derive(triple).vars;
  const edit = (patch: Partial<typeof triple>) => {
    setTriple(slot, { ...triple, ...patch });
    refresh();
  };
  const selected = { light: presetOf("light"), dark: presetOf("dark") };
  return (
    <SettingsPage title={t("account.appearance")}>
      <Choice
        label={t("appearance.theme")}
        value={theme}
        options={[
          ["light", t("appearance.light")],
          ["dark", t("appearance.dark")],
          ["system", t("appearance.system")],
        ]}
        onChange={(v) => {
          setTheme(v);
          setThemeState(v);
          if (v !== "system") setSlot(v);
        }}
      />
      <Card>
        <CardHeader>
          <CardTitle>{t("appearance.presets")}</CardTitle>
        </CardHeader>
        <CardPanel>
          <div className="grid grid-cols-[repeat(auto-fill,minmax(8.5rem,1fr))] gap-x-3 gap-y-4">
            {PRESET_NAMES.map((p) => {
              const kind: Slot = isDark(PRESETS[p]) ? "dark" : "light";
              return (
                <PresetTile
                  key={p}
                  name={p}
                  selected={selected[kind] === p}
                  onPick={() => {
                    applyPreset(p);
                    setThemeState(getTheme());
                    setSlot(kind);
                    refresh();
                  }}
                />
              );
            })}
          </div>
        </CardPanel>
      </Card>
      <Card>
        <CardHeader>
          <CardTitle>{t("appearance.customize")}</CardTitle>
          <CardAction className="gap-2">
            <SegmentedControl aria-label={t("appearance.edit")} role="group">
              {(["light", "dark"] as const).map((s) => (
                <SegmentedControlItem
                  key={s}
                  aria-pressed={slot === s}
                  data-pressed={slot === s ? "" : undefined}
                  onClick={() => setSlot(s)}
                >
                  {t(`appearance.${s}`)}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
            <Button
              size="sm"
              variant="outline"
              disabled={sameTriple(triple, DEFAULTS[slot])}
              onClick={(e) => {
                setTriple(slot, null);
                refresh();
                // the button disables itself: keep keyboard focus in the editor
                e.currentTarget
                  .closest("[data-slot=card]")
                  ?.querySelector<HTMLInputElement>("input:not([type=color])")
                  ?.focus();
              }}
            >
              {t("appearance.reset")}
            </Button>
          </CardAction>
        </CardHeader>
        <CardPanel className="grid gap-6 md:grid-cols-[minmax(0,1fr)_minmax(0,20rem)]">
          <div className="flex flex-col gap-4">
            <ColorField
              label={t("appearance.background")}
              value={triple.background}
              onChange={(background) => edit({ background })}
            />
            <ColorField
              label={t("appearance.accent")}
              value={triple.accent}
              onChange={(accent) => edit({ accent })}
            />
            <div className="flex max-w-64 flex-col gap-2">
              <div className="flex items-center justify-between">
                <span className="font-medium text-muted-foreground text-sm/4">
                  {t("appearance.contrast")}
                </span>
                <span className="text-muted-foreground text-sm tabular-nums">
                  {triple.contrast}
                </span>
              </div>
              <Slider
                min={0}
                max={100}
                value={triple.contrast}
                getAriaLabel={() => t("appearance.contrast")}
                onValueChange={(v) => edit({ contrast: Array.isArray(v) ? v[0] : v })}
              />
            </div>
          </div>
          <Preview vars={vars} />
        </CardPanel>
      </Card>
      <Choice
        label={t("appearance.density")}
        value={density}
        options={[
          ["comfortable", t("appearance.comfortable")],
          ["compact", t("appearance.compact")],
        ]}
        onChange={(v) => {
          setDensity(v);
          setDensityState(v);
        }}
      />
    </SettingsPage>
  );
}
