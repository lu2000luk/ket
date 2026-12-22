// The look of an embedded surface (06 §3.6, 14 §16): scheme, accent, background, contrast, corners and font, the inputs
// everything else is derived from. Shared by the widget studio and the data request form builder.
import { type ReactNode, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Slider } from "@/components/ui/slider";
import { Switch } from "@/components/ui/switch";
import { type MessageKey, t } from "@/lib/i18n";
import type { Look } from "@/lib/widgets";

/** A label and its control; without `id` the control names itself (a group or slider with its own aria-label). */
export function Row({ label, id, children }: { label: string; id?: string; children: ReactNode }) {
  const cls = "font-medium text-muted-foreground text-sm";
  return (
    <div className="grid min-w-0 grid-cols-[112px_minmax(0,1fr)] items-center gap-3">
      {id ? (
        <label htmlFor={id} id={`${id}-l`} className={cls}>
          {label}
        </label>
      ) : (
        <span className={cls} aria-hidden="true">
          {label}
        </span>
      )}
      <div className="flex min-w-0 items-center gap-2">{children}</div>
    </div>
  );
}

export function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: [T, string][];
  onChange: (v: T) => void;
}) {
  return (
    <SegmentedControl role="group" aria-label={label}>
      {options.map(([v, l]) => (
        <SegmentedControlItem
          key={v}
          aria-pressed={value === v}
          data-pressed={value === v ? "" : undefined}
          onClick={() => onChange(v)}
        >
          {l}
        </SegmentedControlItem>
      ))}
    </SegmentedControl>
  );
}

/** What the server refuses in a CSS value (Ket.Feedback.Look), dropped while typing. */
const cssValue = (v: string) => v.replace(/[;{}<>\\@]|\/\*|\*\/|url\(/gi, "");

/** `fff`, `#fff`, `#ffffff` → `#ffffff`. */
const hex6 = (v: string) => {
  const h = v.replace(/^#/, "").toLowerCase();
  return `#${h.length === 3 ? [...h].map((c) => c + c).join("") : h}`;
};

function ColorField({
  id,
  value,
  fallback,
  onChange,
}: {
  id: string;
  value: string | undefined;
  fallback: string;
  onChange: (v: string | undefined) => void;
}) {
  const [text, setText] = useState(value ?? "");
  const [seen, setSeen] = useState(value);
  if (seen !== value) {
    setSeen(value);
    setText(value ?? "");
  }
  return (
    <>
      <input
        type="color"
        aria-labelledby={`${id}-l`}
        value={value ?? fallback}
        onChange={(e) => onChange(e.target.value)}
        className="size-8 shrink-0 cursor-pointer rounded-lg border bg-background p-0.5"
      />
      <Input
        id={id}
        className="w-28 font-mono"
        value={text}
        placeholder={fallback}
        maxLength={7}
        spellCheck={false}
        aria-invalid={(text !== "" && !/^#?([0-9a-f]{3}){1,2}$/i.test(text)) || undefined}
        onChange={(e) => {
          const v = e.target.value.trim();
          setText(v);
          if (v === "") onChange(undefined);
          else if (/^#?[0-9a-f]{6}$/i.test(v)) onChange(hex6(v));
        }}
        // a short hex is complete only once typing stops (#047 is the start of #047857)
        onBlur={() => {
          if (/^#?[0-9a-f]{3}$/i.test(text)) onChange(hex6(text));
        }}
      />
    </>
  );
}

const FONTS: [string, MessageKey][] = [
  ["", "widgets.font_system"],
  ["inherit", "widgets.font_page"],
  ["Inter, system-ui, sans-serif", "widgets.font_inter"],
  ["Georgia, 'Times New Roman', serif", "widgets.font_serif"],
  ["ui-monospace, 'SF Mono', Menlo, monospace", "widgets.font_mono"],
];

export function LookEditor({
  look,
  onChange,
  defaultScheme,
  colorsOnly = false,
}: {
  look: Look;
  onChange: (c: Partial<Look>) => void;
  /** without what only a floating widget has: branding, z-index, CSS variables */
  colorsOnly?: boolean;
  /** what an unset scheme means for this widget (the feedback widget light, the banner the visitor's) */
  defaultScheme: "light" | "auto";
}) {
  const [more, setMore] = useState(look.z !== undefined || !!Object.keys(look.vars ?? {}).length);
  const [fontCustom, setFontCustom] = useState(false);
  const fontKnown = !fontCustom && FONTS.some(([f]) => f === (look.font ?? ""));
  // the built-in look of each widget, so the controls show what is live
  const radius0 = defaultScheme === "auto" && !colorsOnly ? 12 : 10;
  return (
    <>
      <Row label={t("widgets.scheme")}>
        <Segmented
          label={t("widgets.scheme")}
          value={look.scheme ?? defaultScheme}
          options={[
            ["light", t("widgets.scheme_light")],
            ["dark", t("widgets.scheme_dark")],
            ["auto", t("widgets.scheme_auto")],
          ]}
          onChange={(scheme) => onChange({ scheme })}
        />
      </Row>
      <Row label={t("widgets.accent")} id="lk-accent">
        <ColorField
          id="lk-accent"
          value={look.accent}
          fallback={defaultScheme === "auto" && !colorsOnly ? "#18181b" : "#1d4ed8"}
          onChange={(accent) => onChange({ accent })}
        />
      </Row>
      <Row label={t("widgets.background")} id="lk-bg">
        <ColorField
          id="lk-bg"
          value={look.background}
          fallback="#ffffff"
          onChange={(background) => onChange({ background })}
        />
      </Row>
      <Row label={t("widgets.contrast")}>
        <Slider
          min={0}
          max={100}
          step={1}
          value={look.contrast ?? 30}
          getAriaLabel={() => t("widgets.contrast")}
          onValueChange={(v) => onChange({ contrast: Array.isArray(v) ? v[0] : v })}
          className="min-w-0 flex-1 [&_[data-slot=slider-control]]:min-w-0"
        />
        <span className="w-8 text-end text-meta text-muted-foreground tabular-nums">
          {look.contrast ?? 30}
        </span>
      </Row>
      <Row label={t("widgets.radius")}>
        <Slider
          min={0}
          max={24}
          step={1}
          value={look.radius ?? radius0}
          getAriaLabel={() => t("widgets.radius")}
          onValueChange={(v) => onChange({ radius: Array.isArray(v) ? v[0] : v })}
          className="min-w-0 flex-1 [&_[data-slot=slider-control]]:min-w-0"
        />
        <span className="w-8 text-end text-meta text-muted-foreground tabular-nums">
          {look.radius ?? radius0}px
        </span>
      </Row>
      <Row label={t("widgets.font")} id="lk-font">
        <Select
          items={[
            ...FONTS.map(([v, l]) => ({ value: v, label: t(l) })),
            { value: "custom", label: t("widgets.font_custom") },
          ]}
          value={fontKnown ? (look.font ?? "") : "custom"}
          onValueChange={(v) => {
            setFontCustom(v === "custom");
            onChange({ font: v === "custom" ? (look.font ?? "system-ui") : (v as string) });
          }}
        >
          <SelectTrigger id="lk-font" className="min-w-0 flex-1">
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {FONTS.map(([v, l]) => (
              <SelectItem key={v} value={v}>
                {t(l)}
              </SelectItem>
            ))}
            <SelectItem value="custom">{t("widgets.font_custom")}</SelectItem>
          </SelectPopup>
        </Select>
      </Row>
      {!fontKnown && (
        <Row label={t("widgets.font_family")} id="lk-family">
          <Input
            id="lk-family"
            className="font-mono"
            value={look.font ?? ""}
            maxLength={200}
            onChange={(e) => onChange({ font: cssValue(e.target.value) })}
          />
        </Row>
      )}
      {/* the banner never shows the line: a consent dialog carries no branding */}
      {defaultScheme === "light" && !colorsOnly && (
        <Row label={t("widgets.branding")} id="lk-brand">
          <Switch
            id="lk-brand"
            checked={look.branding !== false}
            onCheckedChange={(on) => onChange({ branding: on ? undefined : false })}
          />
        </Row>
      )}
      {colorsOnly ? null : more ? (
        <>
          <Row label={t("widgets.z")} id="lk-z">
            <Input
              id="lk-z"
              type="number"
              inputMode="numeric"
              className="w-40 tabular-nums"
              min={0}
              max={2147483647}
              placeholder="2147483000"
              value={look.z ?? ""}
              onChange={(e) =>
                onChange({
                  z:
                    e.target.value === ""
                      ? undefined
                      : Math.min(2147483647, Math.max(0, Math.trunc(Number(e.target.value)))),
                })
              }
            />
          </Row>
          <VarsEditor vars={look.vars ?? {}} onChange={(vars) => onChange({ vars })} />
        </>
      ) : (
        <div>
          <Button
            type="button"
            size="xs"
            variant="outline"
            className="rounded-full"
            onClick={() => setMore(true)}
          >
            {t("widgets.more")}
          </Button>
        </div>
      )}
    </>
  );
}

function VarsEditor({
  vars,
  onChange,
}: {
  vars: Record<string, string>;
  onChange: (v: Record<string, string>) => void;
}) {
  const rows = Object.entries(vars);
  const [name, setName] = useState("");
  const [val, setVal] = useState("");
  const nameOk = /^--[A-Za-z0-9_-]{1,60}$/.test(name);
  return (
    <div className="flex flex-col gap-2">
      <span className="font-medium text-muted-foreground text-sm">{t("widgets.vars")}</span>
      {rows.map(([k, v]) => (
        <div key={k} className="flex min-w-0 items-center gap-2">
          <code className="min-w-0 flex-1 truncate font-mono text-mono">{k}</code>
          <Input
            aria-label={k}
            className="min-w-0 flex-1 font-mono"
            value={v}
            maxLength={200}
            onChange={(e) => onChange({ ...vars, [k]: cssValue(e.target.value) })}
          />
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("widgets.var_remove", { name: k })}
            onClick={() => onChange(Object.fromEntries(rows.filter(([x]) => x !== k)))}
          >
            ×
          </Button>
        </div>
      ))}
      <div className="flex min-w-0 items-center gap-2">
        <Input
          aria-label={t("widgets.var_name")}
          placeholder="--ket-fb-backdrop"
          className="min-w-0 flex-1 font-mono"
          value={name}
          aria-invalid={(name !== "" && !nameOk) || undefined}
          onChange={(e) => setName(e.target.value.trim())}
        />
        <Input
          aria-label={t("widgets.var_value")}
          placeholder="rgb(0 0 0 / .6)"
          className="min-w-0 flex-1 font-mono"
          value={val}
          maxLength={200}
          onChange={(e) => setVal(cssValue(e.target.value))}
        />
        <Button
          type="button"
          variant="outline"
          disabled={!nameOk || !val || rows.length >= 30}
          onClick={() => {
            onChange({ ...vars, [name]: val });
            setName("");
            setVal("");
          }}
        >
          {t("widgets.add")}
        </Button>
      </div>
    </div>
  );
}
