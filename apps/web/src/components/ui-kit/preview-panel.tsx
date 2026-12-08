// The editor's live preview (19 §13.3, §13.4): device (phone, tablet, desktop, Android webview) and rotation,
// light and dark, the look's three inputs, the fixture state or worst-case data, locale (RTL), the host page
// backdrop, motion (preset, curve or spring, replay, slow motion, reduced motion), the accessibility check with
// the focus order, and the log of the actions the UI called.
import { Accessibility, Ellipsis, ImageUp, Palette, Play, RotateCw, Waves } from "lucide-react";
import { type ReactNode, useEffect, useId, useMemo, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Slider } from "@/components/ui/slider";
import { Switch } from "@/components/ui/switch";
import { t } from "@/lib/i18n";
import {
  type CompileBuild,
  deepMerge,
  type Files,
  fixturesOf,
  isRtl,
  type Kind,
  type Look,
  localeTable,
  manifestOf,
  stringsFor,
  variantProps,
  worstCase,
} from "@/lib/ui-kit";
import {
  compactMotion,
  type Motion,
  type MotionSpec,
  PRESET_NAMES,
  type Preset,
} from "@/lib/ui-kit-motion";
import { CurveEditor } from "./curve-editor";
import type { A11yResult } from "./frame-host";
import { ProblemList, previewProps, readScheme, Segmented } from "./parts";
import { type Backdrop, DEVICES, PreviewFrame, type PreviewHandle } from "./preview-frame";

const WORST = "__worst";

export function PreviewPanel({
  kind,
  build,
  files,
  look: envLook,
  variant = null,
  locale: showLocale,
  image: initialImage,
  onMotion,
  className,
}: {
  kind: Kind;
  build: CompileBuild | null | undefined;
  /** the working files (fixtures, strings, manifest) */
  files: Files;
  look?: Look | null;
  variant?: string | null;
  /** switch the preview to this locale (the locale matrix's "preview") */
  locale?: string;
  /** a screenshot of the customer's site to start on as the host backdrop ("Create with agent") */
  image?: string | null;
  /** writes `ui.json` motion; absent when read-only */
  onMotion?: (which: "enter" | "exit", m: Motion) => void;
  className?: string;
}) {
  const manifest = manifestOf(files);
  const fixtures = Object.keys(fixturesOf(files)).sort();
  const table = localeTable(files);
  const [device, setDevice] = useState("desktop");
  const [rotate, setRotate] = useState(false);
  // starts in the dashboard's own scheme, like the gallery thumbs
  const [scheme, setScheme] = useState<"light" | "dark">(readScheme);
  const [picked, setState] = useState<string | null>(null);
  const state = picked ?? fixtures[0] ?? "";
  const [pickedLocale, setLocale] = useState<string | null>(null);
  const locale = pickedLocale ?? table.default;
  const [backdrop, setBackdrop] = useState<Backdrop>(initialImage ? "shot" : "app");
  const [image, setImage] = useState<string | null>(initialImage ?? null);
  const [look, setLook] = useState<Look>({});
  const [rate, setRate] = useState(1);
  const [reduced, setReduced] = useState(false);
  const [replay, setReplay] = useState(0);
  const [order, setOrder] = useState(false);
  const [which, setWhich] = useState<"enter" | "exit">("enter");
  const [a11y, setA11y] = useState<A11yResult[] | null>(null);
  const [checking, setChecking] = useState(false);
  const [log, setLog] = useState<{ n: number; name: string; args: unknown[] }[]>([]);
  const handle = useRef<PreviewHandle | null>(null);
  const uid = useId();
  useEffect(() => {
    if (showLocale) setLocale(showLocale);
  }, [showLocale]);
  const fileInput = useRef<HTMLInputElement>(null);

  const dev = DEVICES.find((d) => d.id === device) ?? DEVICES[2];
  const props = useMemo(() => {
    const base = previewProps(kind, files, state === WORST ? undefined : state);
    const withVariant = deepMerge(base, variantProps(files, variant)) as Record<string, unknown>;
    return state === WORST ? (worstCase(withVariant) as Record<string, unknown>) : withVariant;
  }, [kind, files, state, variant]);
  const strings = useMemo(() => {
    const s = stringsFor(files, locale);
    return state === WORST ? (worstCase(s) as Record<string, string>) : s;
  }, [files, locale, state]);
  const motion = (manifest.motion ?? {}) as { enter?: Motion; exit?: Motion };
  const spec: MotionSpec =
    typeof motion[which] === "string"
      ? { preset: motion[which] as Preset }
      : ((motion[which] as MotionSpec) ?? {});

  async function check() {
    setChecking(true);
    try {
      setA11y((await handle.current?.check()) ?? []);
    } finally {
      setChecking(false);
    }
  }

  // a pressed toggle inside the "more" popover: label on the left, switch on the right
  const toggle = (id: string, label: string, on: boolean, set: (v: boolean) => void) => (
    <label className="flex items-center justify-between gap-3 text-meta" htmlFor={`${uid}-${id}`}>
      {label}
      <Switch id={`${uid}-${id}`} checked={on} onCheckedChange={set} />
    </label>
  );
  return (
    <div className={`flex min-h-0 min-w-0 flex-col ${className ?? ""}`}>
      <div
        className="flex min-w-0 flex-wrap items-center gap-2 border-b p-2"
        role="toolbar"
        aria-label={t("uikit.preview_tools")}
      >
        <Pick
          label={t("uikit.device")}
          value={device}
          onChange={setDevice}
          options={DEVICES.map((d) => [d.id, t(`uikit.device_${d.id}` as "uikit.device_phone")])}
        />
        <Button
          size="icon-sm"
          variant={rotate ? "secondary" : "ghost"}
          aria-pressed={rotate}
          aria-label={t("uikit.rotate")}
          onClick={() => setRotate((r) => !r)}
        >
          <RotateCw aria-hidden />
        </Button>
        <Segmented
          label={t("uikit.scheme")}
          value={scheme}
          options={[
            ["light", t("uikit.light")],
            ["dark", t("uikit.dark")],
          ]}
          onChange={setScheme}
        />
        <Pick
          label={t("uikit.state")}
          value={state}
          onChange={setState}
          options={[
            ...fixtures.map((f): [string, string] => [f, f]),
            [WORST, t("uikit.worst_case")],
          ]}
        />
        {table.locales.length > 1 && (
          <Pick
            label={t("uikit.locale")}
            value={locale}
            onChange={setLocale}
            options={table.locales.map((l): [string, string] => [
              l,
              isRtl(l, manifest) ? `${l} · RTL` : l,
            ])}
          />
        )}
        <input
          ref={fileInput}
          type="file"
          accept="image/*"
          className="hidden"
          aria-label={t("uikit.backdrop_upload")}
          onChange={(e) => {
            const f = e.target.files?.[0];
            if (!f) return;
            const r = new FileReader();
            r.onload = () => {
              setImage(String(r.result));
              setBackdrop("shot");
            };
            r.readAsDataURL(f);
          }}
        />
        <Popover>
          <PopoverTrigger render={<Button size="sm" variant="outline" />}>
            <Palette aria-hidden />
            {t("uikit.look")}
          </PopoverTrigger>
          <PopoverPopup align="start" className="w-[min(320px,calc(100vw-2rem))]">
            <PopoverTitle className="mb-3 text-section">{t("uikit.look")}</PopoverTitle>
            <LookControls
              look={{ ...envLook, ...look }}
              onChange={(c) => setLook((l) => ({ ...l, ...c }))}
            />
          </PopoverPopup>
        </Popover>
        <Popover>
          <PopoverTrigger render={<Button size="sm" variant="outline" />}>
            <Waves aria-hidden />
            {t("uikit.motion")}
          </PopoverTrigger>
          <PopoverPopup align="start" className="w-[min(340px,calc(100vw-2rem))]">
            <div className="flex flex-col gap-3">
              <div className="flex items-center justify-between gap-2">
                <Segmented
                  label={t("uikit.motion")}
                  value={which}
                  options={[
                    ["enter", t("uikit.enter")],
                    ["exit", t("uikit.exit")],
                  ]}
                  onChange={setWhich}
                />
                <Pick
                  label={t("uikit.preset")}
                  value={spec.preset ?? "fade"}
                  onChange={(p) => onMotion?.(which, p as Preset)}
                  options={PRESET_NAMES.map((p): [string, string] => [p, p])}
                  disabled={!onMotion}
                />
              </div>
              {onMotion && (spec.preset ?? "fade") !== "none" && (
                <CurveEditor value={spec} onChange={(m) => onMotion(which, compactMotion(m))} />
              )}
            </div>
          </PopoverPopup>
        </Popover>
        <Button
          size="icon-sm"
          variant="ghost"
          aria-label={t("uikit.replay")}
          onClick={() => setReplay((r) => r + 1)}
        >
          <Play aria-hidden />
        </Button>
        <Popover>
          <PopoverTrigger
            render={
              <Button
                size="icon-sm"
                variant={rate < 1 || reduced || order || backdrop !== "app" ? "secondary" : "ghost"}
                aria-label={t("uikit.more_preview")}
              />
            }
          >
            <Ellipsis aria-hidden />
          </PopoverTrigger>
          <PopoverPopup align="end" className="w-[min(280px,calc(100vw-2rem))]">
            <div className="flex flex-col gap-3">
              <div className="flex items-center justify-between gap-3 text-meta">
                {t("uikit.backdrop")}
                <span className="flex items-center gap-1">
                  {backdrop === "shot" && (
                    <Button
                      size="icon-sm"
                      variant="ghost"
                      aria-label={t("uikit.backdrop_upload")}
                      onClick={() => fileInput.current?.click()}
                    >
                      <ImageUp aria-hidden />
                    </Button>
                  )}
                  <Pick
                    label={t("uikit.backdrop")}
                    value={backdrop}
                    onChange={(b) =>
                      b === "shot" && !image
                        ? fileInput.current?.click()
                        : setBackdrop(b as Backdrop)
                    }
                    options={[
                      ["blank", t("uikit.backdrop_blank")],
                      ["app", t("uikit.backdrop_app")],
                      ["shot", t("uikit.backdrop_shot")],
                    ]}
                  />
                </span>
              </div>
              {toggle("slow", t("uikit.slow_motion"), rate < 1, (v) => {
                setRate(v ? 0.25 : 1);
                setReplay((r) => r + 1);
              })}
              {toggle("rm", t("uikit.reduced_motion"), reduced, setReduced)}
              {toggle("order", t("uikit.focus_order"), order, setOrder)}
            </div>
          </PopoverPopup>
        </Popover>
        <Button
          size="sm"
          variant="outline"
          className="ms-auto"
          loading={checking}
          disabled={!build}
          onClick={() => void check()}
        >
          <Accessibility aria-hidden />
          {t("uikit.check_a11y")}
        </Button>
      </div>
      <PreviewFrame
        label={t("uikit.preview")}
        build={build}
        kind={kind}
        props={props}
        look={{ ...envLook, ...look }}
        scheme={scheme}
        locale={locale}
        dir={isRtl(locale, manifest) ? "rtl" : "ltr"}
        strings={strings}
        device={dev}
        rotate={rotate}
        motion={motion}
        rate={rate}
        reduced={reduced}
        backdrop={backdrop}
        image={image}
        replay={replay}
        order={order}
        checkRef={handle}
        onAction={(name, args) =>
          setLog((l) => [{ n: (l[0]?.n ?? 0) + 1, name, args }, ...l].slice(0, 50))
        }
        className="min-h-80 flex-1 bg-muted/40 p-4"
      />
      {(a11y || log.length > 0) && (
        <div className="grid max-h-56 min-h-0 border-t sm:grid-cols-2">
          {a11y && (
            <Section title={t("uikit.a11y_title", { n: a11y.length })}>
              <ProblemList
                empty={t("uikit.a11y_ok")}
                items={a11y.map((r) => ({
                  severity: r.severity,
                  message: r.text,
                  where: r.value ? (r.min ? `${r.value} / ${r.min}` : r.value) : undefined,
                }))}
              />
            </Section>
          )}
          {log.length > 0 && (
            <Section title={t("uikit.actions_log")}>
              <ul className="flex flex-col font-mono text-meta" data-testid="action-log">
                {log.map((a) => (
                  <li key={a.n} className="truncate px-3 py-1">
                    {a.name}({a.args.map((x) => JSON.stringify(x)).join(", ")})
                  </li>
                ))}
              </ul>
            </Section>
          )}
        </div>
      )}
    </div>
  );
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="flex min-h-0 flex-col overflow-auto border-b sm:border-e sm:border-b-0">
      <h3 className="sticky top-0 bg-card px-3 py-1.5 font-medium text-meta">{title}</h3>
      {children}
    </section>
  );
}

function Pick<T extends string>({
  label,
  value,
  options,
  onChange,
  disabled,
}: {
  label: string;
  value: T;
  options: [T, string][];
  onChange: (v: T) => void;
  disabled?: boolean;
}) {
  return (
    <Select
      items={options.map(([v, l]) => ({ value: v, label: l }))}
      value={value}
      onValueChange={(v) => onChange(v as T)}
      disabled={disabled}
    >
      <SelectTrigger size="sm" className="w-auto min-w-28" aria-label={label}>
        <SelectValue />
      </SelectTrigger>
      <SelectPopup>
        {options.map(([v, l]) => (
          <SelectItem key={v} value={v}>
            {l}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}

/** The look's three inputs (accent, background, contrast; 06 §3.6) and the radius, for the preview only. */
function LookControls({ look, onChange }: { look: Look; onChange: (c: Partial<Look>) => void }) {
  const row = (label: string, control: ReactNode) => (
    <div className="grid grid-cols-[6rem_minmax(0,1fr)] items-center gap-2 text-meta">
      <span className="text-muted-foreground">{label}</span>
      <div className="flex min-w-0 items-center gap-2">{control}</div>
    </div>
  );
  const color = (key: "accent" | "background", label: string, fallback: string) =>
    row(
      label,
      <>
        <input
          type="color"
          aria-label={label}
          value={look[key] ?? fallback}
          onChange={(e) => onChange({ [key]: e.target.value })}
          className="size-7 shrink-0 cursor-pointer rounded-md border bg-background p-0.5"
        />
        <Input
          size="sm"
          className="font-mono"
          aria-label={label}
          value={look[key] ?? ""}
          placeholder={fallback}
          onChange={(e) =>
            /^#[0-9a-f]{6}$/i.test(e.target.value) && onChange({ [key]: e.target.value })
          }
        />
      </>,
    );
  const slider = (key: "contrast" | "radius", label: string, max: number, dflt: number) =>
    row(
      label,
      <>
        <Slider
          min={0}
          max={max}
          step={1}
          value={look[key] ?? dflt}
          getAriaLabel={() => label}
          onValueChange={(v) => onChange({ [key]: Array.isArray(v) ? v[0] : v })}
          className="min-w-0 flex-1 [&_[data-slot=slider-control]]:min-w-0"
        />
        <span className="w-8 text-end tabular-nums">{look[key] ?? dflt}</span>
      </>,
    );
  return (
    <div className="flex flex-col gap-2.5">
      {color("accent", t("widgets.accent"), "#1d4ed8")}
      {color("background", t("widgets.background"), "#ffffff")}
      {slider("contrast", t("widgets.contrast"), 100, 30)}
      {slider("radius", t("widgets.radius"), 24, 12)}
    </div>
  );
}
