// `/settings/widgets`, the widget studio (06 §3.6 "Widget look", 08 §2.5): the look and fields of the embedded widgets
// (feedback widget, crash report dialog, consent banner) edited at one scope (the project default or this env's
// override, per key) next to a live preview of the real SDK widgets in light and dark, with "Get code". Everything
// goes through feedback_settings.get / feedback_settings.update (key `look` plus the widget fields).
import { kindLabel, strings } from "@ket/ui/feedback";
import { createFileRoute, Link } from "@tanstack/react-router";
import { type ChangeEvent, type ReactNode, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { OptionsEditor } from "@/components/feedback/parts";
import { Page, PageHeader, Panel } from "@/components/page";
import { Loaded, useSave } from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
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
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { ChipList } from "@/components/widgets/chip-list";
import { GetCode } from "@/components/widgets/get-code";
import { IconPicker } from "@/components/widgets/icon-picker";
import { WidgetPreview } from "@/components/widgets/preview";
import { useOpQuery } from "@/lib/api";
import type { FeedbackSettings } from "@/lib/feedback";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import {
  BUILTIN,
  LOCALES,
  type Look,
  type Patch,
  resolve,
  TEXT_KEYS,
  WIDGET_KEYS,
  WIDGETS,
  type Widget,
  type WidgetFields,
  type WidgetKey,
  withBuiltin,
} from "@/lib/widgets";

export const Route = createFileRoute("/$org/$project/$env/settings/widgets")({
  validateSearch: (s: Record<string, unknown>): { widget?: Widget } =>
    WIDGETS.includes(s.widget as Widget) && s.widget !== "feedback"
      ? { widget: s.widget as Widget }
      : {},
  head: () => ({ meta: [{ title: `${t("widgets.title")} · Ket` }] }),
  component: WidgetsPage,
});

function WidgetsPage() {
  const { project, env } = Route.useRouteContext();
  const projectQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
  });
  const envQ = useOpQuery<FeedbackSettings>("feedback_settings.get", {
    project_id: project.id,
    env_id: env.id,
  });
  if (!can(project, "feedback:read")) return <NoAccess />;
  return (
    <Page className="gap-4">
      <Loaded q={projectQ} rows={6}>
        {(p) => <Loaded q={envQ}>{(e) => <Studio p={p} e={e} />}</Loaded>}
      </Loaded>
    </Page>
  );
}

type Scope = "project" | "env";

const SECTION_KEYS: Record<string, WidgetKey[]> = {
  look: ["look"],
  fields: ["kinds", "sentiment_options", "email_field", "screenshots", "consent_text"],
};

function Studio({ p, e }: { p: FeedbackSettings; e: FeedbackSettings }) {
  const { org, project, env } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  const navigate = Route.useNavigate();
  const widget: Widget = search.widget ?? "feedback";
  const envOverrides = WIDGET_KEYS.filter((k) => e.stored[k] != null);
  const [scope, setScope] = useState<Scope>(envOverrides.length ? "env" : "project");
  const [patches, setPatches] = useState<Record<Scope, Patch>>({ project: {}, env: {} });
  const [locale, setLocale] = useState("en");
  const [open, setOpen] = useState(true);
  const writable = can(project, "feedback:write");
  const save = useSave("feedback_settings.update", () =>
    setPatches((ps) => ({ ...ps, [scope]: {} })),
  );
  const consent = useOpQuery<{ banner?: Record<string, unknown> | null }>(
    "consent_configs.get",
    { env_id: env.id },
    { retry: false, enabled: widget === "banner" },
  );

  const patch = patches[scope];
  const projectFields = resolve(p.effective, BUILTIN, patches.project);
  const inherited = scope === "env" ? withBuiltin(p.effective) : BUILTIN;
  const stored = scope === "env" ? e.stored : p.stored;
  const fields = scope === "env" ? resolve(e.effective, inherited, patch) : projectFields;
  const isSet = (k: WidgetKey) => (k in patch ? patch[k] !== null : stored[k] != null);
  const dirty = Object.keys(patch).length > 0;
  const set = <K extends WidgetKey>(k: K, v: WidgetFields[K] | null) =>
    setPatches((ps) => ({ ...ps, [scope]: { ...ps[scope], [k]: v } }));
  const look: Look = fields.look ?? {};
  const setLook = (change: Partial<Look>) => set("look", clean({ ...look, ...change }));
  const inheritedNames = WIDGET_KEYS.filter((k) => !isSet(k)).map((k) => t(KEY_LABEL[k]));

  return (
    <>
      <PageHeader
        title={t("widgets.title")}
        actions={
          <>
            <SegmentedControl role="group" aria-label={t("widgets.scope")}>
              {(["project", "env"] as const).map((s) => (
                <SegmentedControlItem
                  key={s}
                  aria-pressed={scope === s}
                  data-pressed={scope === s ? "" : undefined}
                  onClick={() => setScope(s)}
                >
                  {s === "project" ? t("widgets.scope_project") : env.name}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
            <GetCode
              widget={widget}
              look={fields.look}
              orgId={org.id}
              env={env}
              canCreateKey={can(org, "keys:write")}
            />
          </>
        }
        meta={
          scope === "env" && (
            <span>
              {inheritedNames.length === 0
                ? t("widgets.scope_env_all", { env: env.name })
                : inheritedNames.length === WIDGET_KEYS.length
                  ? t("widgets.scope_env_none")
                  : t("widgets.scope_env_some", { list: inheritedNames.join(", ") })}
            </span>
          )
        }
      />
      <AgentChangeLine type="feedback_settings" op="feedback_settings.*" />
      <Tabs
        value={widget}
        onValueChange={(w) =>
          void navigate({ search: w === "feedback" ? {} : { widget: w as Widget }, replace: true })
        }
      >
        <TabsList>
          {WIDGETS.map((w) => (
            <TabsTab key={w} value={w}>
              {t(`widgets.w_${w}` as MessageKey)}
            </TabsTab>
          ))}
        </TabsList>
      </Tabs>
      <div className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[440px_minmax(0,1fr)] lg:items-start">
        <div className="order-last flex min-w-0 flex-col gap-4 lg:sticky lg:top-4 lg:order-2">
          <div className="flex flex-wrap items-center gap-2">
            {widget !== "banner" && (
              <SegmentedControl role="group" aria-label={t("widgets.preview_state")}>
                {([true, false] as const).map((o) => (
                  <SegmentedControlItem
                    key={String(o)}
                    aria-pressed={open === o}
                    data-pressed={open === o ? "" : undefined}
                    onClick={() => setOpen(o)}
                  >
                    {o ? t("widgets.preview_open") : t("widgets.preview_closed")}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
            )}
            <LocaleSelect value={locale} onChange={setLocale} look={look} />
          </div>
          <WidgetPreview
            widget={widget}
            fields={fields}
            locale={locale}
            open={open}
            banner={consent.data?.banner ?? null}
          />
        </div>
        <form
          aria-label={t("widgets.editor")}
          className="flex min-w-0 flex-col gap-6 lg:order-1"
          onSubmit={(ev) => {
            ev.preventDefault();
            save.mutate({
              project_id: project.id,
              ...(scope === "env" ? { env_id: env.id } : {}),
              ...patch,
            });
          }}
        >
          <fieldset disabled={!writable} className="flex min-w-0 flex-col gap-6">
            <Block
              title={t("widgets.look")}
              mark={<ScopeMark k={SECTION_KEYS.look} scope={scope} isSet={isSet} set={set} />}
            >
              <LookEditor
                look={look}
                onChange={setLook}
                defaultScheme={widget === "banner" ? "auto" : "light"}
              />
            </Block>
            {widget === "feedback" && (
              <Block
                title={t("widgets.button")}
                mark={<ScopeMark k={SECTION_KEYS.look} scope={scope} isSet={isSet} set={set} />}
              >
                <TriggerEditor look={look} onChange={setLook} locale={locale} />
              </Block>
            )}
            {widget === "feedback" && (
              <Block
                title={t("widgets.fields")}
                mark={<ScopeMark k={SECTION_KEYS.fields} scope={scope} isSet={isSet} set={set} />}
              >
                <FieldsEditor
                  fields={fields}
                  set={set}
                  locale={locale}
                  // remount when the scope or the saved list changes, so "stored" values are those of the scope
                  key={`${scope}:${JSON.stringify(stored.sentiment_options ?? null)}`}
                />
              </Block>
            )}
            {widget !== "banner" && (
              <Block
                title={t("widgets.texts")}
                mark={<ScopeMark k={SECTION_KEYS.look} scope={scope} isSet={isSet} set={set} />}
              >
                <TextsEditor
                  keys={TEXT_KEYS[widget]}
                  kinds={widget === "feedback" ? fields.kinds : []}
                  look={look}
                  locale={locale}
                  onLocale={setLocale}
                  onChange={setLook}
                />
              </Block>
            )}
            {widget === "banner" && (
              <p className="text-body">
                <Link
                  to="/$org/$project/$env/compliance/consent"
                  params={params}
                  className="text-foreground underline underline-offset-2"
                >
                  {t("widgets.banner_link")}
                </Link>
              </p>
            )}
          </fieldset>
          {writable && dirty && (
            <div className="sticky bottom-0 flex items-center justify-end gap-2 border-t bg-background py-3 motion-safe:animate-in motion-safe:fade-in">
              <span className="me-auto text-meta text-muted-foreground">
                {scope === "env"
                  ? t("widgets.unsaved_env", { env: env.name })
                  : t("widgets.unsaved_project")}
              </span>
              <Button
                type="button"
                variant="ghost"
                onClick={() => setPatches((ps) => ({ ...ps, [scope]: {} }))}
              >
                {t("widgets.discard")}
              </Button>
              <Button type="submit" loading={save.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
      </div>
    </>
  );
}

const KEY_LABEL: Record<WidgetKey, MessageKey> = {
  look: "widgets.k_look",
  kinds: "fb.kinds",
  sentiment_options: "fb.sentiment_options",
  email_field: "widgets.k_email",
  screenshots: "widgets.k_screenshots",
  consent_text: "fb.consent_text",
};

/** Drops empty values, so an unset field stays inherited from the SDK's defaults. */
function clean(l: Look): Look {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(l)) {
    if (v === undefined || v === "" || (typeof v === "number" && Number.isNaN(v))) continue;
    if (k === "trigger" || k === "vars" || k === "strings") {
      const inner = Object.fromEntries(
        Object.entries(v as Record<string, unknown>).filter(
          ([, x]) =>
            x !== undefined &&
            !(k !== "trigger" && x === "") &&
            !(typeof x === "object" && x && Object.keys(x).length === 0),
        ),
      );
      if (Object.keys(inner).length) out[k] = inner;
    } else out[k] = v;
  }
  return out as Look;
}

/** A titled editor section on the panel surface; `mark` says whether the scope sets it or inherits it. */
function Block({
  title,
  hint,
  mark,
  children,
}: {
  title: string;
  hint?: string;
  mark?: ReactNode;
  children: ReactNode;
}) {
  return (
    <section aria-label={title} className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-7 items-center gap-2">
        <h2 className="text-section">{title}</h2>
        {hint && <span className="text-meta text-muted-foreground">{hint}</span>}
        <span className="ms-auto">{mark}</span>
      </div>
      <Panel className="flex min-w-0 flex-col gap-4 p-4">{children}</Panel>
    </section>
  );
}

function ScopeMark({
  k,
  scope,
  isSet,
  set,
}: {
  k: WidgetKey[];
  scope: Scope;
  isSet: (k: WidgetKey) => boolean;
  set: <K extends WidgetKey>(k: K, v: WidgetFields[K] | null) => void;
}) {
  const { env } = Route.useRouteContext();
  const own = k.filter(isSet);
  if (scope === "project")
    return own.length ? null : (
      <span className="text-meta text-muted-foreground">{t("widgets.builtin")}</span>
    );
  if (!own.length)
    return <span className="text-meta text-muted-foreground">{t("widgets.inherited")}</span>;
  return (
    <span className="flex items-center gap-2 text-meta">
      <span className="text-foreground">{t("widgets.set_for", { env: env.name })}</span>
      <Button
        type="button"
        size="xs"
        variant="ghost"
        onClick={() => {
          for (const x of own) set(x, null);
        }}
      >
        {t("widgets.use_project")}
      </Button>
    </span>
  );
}

/** A label and its control; without `id` the control names itself (a group or slider with its own aria-label). */
function Row({ label, id, children }: { label: string; id?: string; children: ReactNode }) {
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

function Segmented<T extends string>({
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

/** `fff`, `#fff`, `#ffffff` → `#ffffff`. */
/** What the server refuses in a CSS value (Ket.Feedback.Look), dropped while typing. */
const cssValue = (v: string) => v.replace(/[;{}<>\\@]|\/\*|\*\/|url\(/gi, "");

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

function LookEditor({
  look,
  onChange,
  defaultScheme,
}: {
  look: Look;
  onChange: (c: Partial<Look>) => void;
  /** what an unset scheme means for this widget (the feedback widget light, the banner the visitor's) */
  defaultScheme: "light" | "auto";
}) {
  const [more, setMore] = useState(look.z !== undefined || !!Object.keys(look.vars ?? {}).length);
  const [fontCustom, setFontCustom] = useState(false);
  const fontKnown = !fontCustom && FONTS.some(([f]) => f === (look.font ?? ""));
  // the built-in look of each widget, so the controls show what is live
  const radius0 = defaultScheme === "auto" ? 12 : 10;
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
          fallback={defaultScheme === "auto" ? "#18181b" : "#1d4ed8"}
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
      {defaultScheme === "light" && (
        <Row label={t("widgets.branding")} id="lk-brand">
          <Switch
            id="lk-brand"
            checked={look.branding !== false}
            onCheckedChange={(on) => onChange({ branding: on ? undefined : false })}
          />
        </Row>
      )}
      {more ? (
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

const POSITIONS = ["bottom-right", "bottom-left", "top-right", "top-left"] as const;

function TriggerEditor({
  look,
  onChange,
  locale,
}: {
  look: Look;
  onChange: (c: Partial<Look>) => void;
  locale: string;
}) {
  const tr = look.trigger ?? {};
  const setT = (c: Partial<NonNullable<Look["trigger"]>>) => onChange({ trigger: { ...tr, ...c } });
  const num = (v: string) =>
    v === "" ? undefined : Math.min(400, Math.max(0, Math.trunc(Number(v))));
  return (
    <>
      <Row label={t("widgets.position")} id="tr-pos">
        <Select
          items={POSITIONS.map((p) => ({ value: p, label: t(`widgets.pos_${p}` as MessageKey) }))}
          value={tr.position ?? "bottom-right"}
          onValueChange={(v) => setT({ position: v as (typeof POSITIONS)[number] })}
        >
          <SelectTrigger id="tr-pos" className="min-w-0 flex-1">
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {POSITIONS.map((p) => (
              <SelectItem key={p} value={p}>
                {t(`widgets.pos_${p}` as MessageKey)}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      </Row>
      <Row label={t("widgets.offset")} id="tr-x">
        <Input
          id="tr-x"
          type="number"
          inputMode="numeric"
          aria-label={t("widgets.offset_x")}
          className="w-20 tabular-nums"
          min={0}
          max={400}
          placeholder="16"
          value={tr.x ?? ""}
          onChange={(e) => setT({ x: num(e.target.value) })}
        />
        <span className="text-meta text-muted-foreground">×</span>
        <Input
          type="number"
          inputMode="numeric"
          aria-label={t("widgets.offset_y")}
          className="w-20 tabular-nums"
          min={0}
          max={400}
          placeholder="16"
          value={tr.y ?? ""}
          onChange={(e) => setT({ y: num(e.target.value) })}
        />
        <span className="text-meta text-muted-foreground">px</span>
      </Row>
      <Row label={t("widgets.trigger_text")} id="tr-label">
        <IconPicker
          label={t("widgets.trigger_icon")}
          value={tr.icon}
          onChange={(icon) => setT({ icon: icon ?? undefined })}
        />
        <Input
          id="tr-label"
          className="min-w-0 flex-1"
          maxLength={40}
          value={tr.label ?? ""}
          placeholder={strings(locale).trigger}
          onChange={(e) => setT({ label: e.target.value || undefined })}
        />
      </Row>
      {tr.icon && (
        <div className="flex items-center gap-2 ps-[124px] text-sm">
          <Switch
            aria-label={t("widgets.icon_only")}
            checked={tr.label === ""}
            onCheckedChange={(on) => setT({ label: on ? "" : undefined })}
          />
          <span aria-hidden>{t("widgets.icon_only")}</span>
        </div>
      )}
      <Row label={t("widgets.size")}>
        <Segmented
          label={t("widgets.size")}
          value={tr.size ?? "md"}
          options={[
            ["sm", t("widgets.size_sm")],
            ["md", t("widgets.size_md")],
            ["lg", t("widgets.size_lg")],
          ]}
          onChange={(size) => setT({ size })}
        />
      </Row>
    </>
  );
}

function FieldsEditor({
  fields,
  set,
  locale,
}: {
  fields: WidgetFields;
  set: <K extends WidgetKey>(k: K, v: WidgetFields[K] | null) => void;
  locale: string;
}) {
  const s = strings(locale);
  const [consent, setConsent] = useState(!!fields.consent_text);
  return (
    <>
      <div className="flex flex-col gap-2">
        <span className="font-medium text-muted-foreground text-sm">{t("fb.kinds")}</span>
        <ChipList
          label={t("fb.kinds")}
          value={fields.kinds}
          labelOf={(k) => kindLabel(s, k)}
          onChange={(kinds) => set("kinds", kinds)}
        />
      </div>
      <div className="flex flex-col gap-1">
        <span className="font-medium text-muted-foreground text-sm">
          {t("fb.sentiment_options")}
        </span>
        <OptionsEditor
          label={t("fb.sentiment_options")}
          value={fields.sentiment_options}
          onChange={(o) => set("sentiment_options", o)}
        />
      </div>
      <div className="flex items-center justify-between gap-3 text-sm">
        <span aria-hidden>{t("fb.email_field")}</span>
        <Switch
          aria-label={t("fb.email_field")}
          checked={fields.email_field}
          onCheckedChange={(v) => set("email_field", v)}
        />
      </div>
      <div className="flex items-center justify-between gap-3 text-sm">
        <span aria-hidden>{t("fb.screenshots")}</span>
        <Switch
          aria-label={t("fb.screenshots")}
          checked={fields.screenshots}
          onCheckedChange={(v) => set("screenshots", v)}
        />
      </div>
      {consent ? (
        <div className="flex flex-col gap-1.5">
          <label htmlFor="fb-consent" className="font-medium text-muted-foreground text-sm">
            {t("fb.consent_text")}
          </label>
          <Textarea
            id="fb-consent"
            rows={2}
            maxLength={500}
            value={fields.consent_text ?? ""}
            onChange={(e) => set("consent_text", e.target.value || null)}
          />
          <p className="text-meta text-muted-foreground">{t("widgets.consent_hint")}</p>
        </div>
      ) : (
        <div>
          <Button
            type="button"
            size="xs"
            variant="outline"
            className="rounded-full"
            onClick={() => setConsent(true)}
          >
            {t("widgets.add_consent")}
          </Button>
        </div>
      )}
    </>
  );
}

function LocaleSelect({
  value,
  onChange,
  look,
}: {
  value: string;
  onChange: (l: string) => void;
  look: Look;
}) {
  const all = [...new Set([...LOCALES, ...Object.keys(look.strings ?? {}), value])];
  return (
    <Select
      items={all.map((l) => ({ value: l, label: l }))}
      value={value}
      onValueChange={(v) => onChange(v as string)}
    >
      <SelectTrigger aria-label={t("widgets.locale")} className="w-28">
        <SelectValue />
      </SelectTrigger>
      <SelectPopup>
        {all.map((l) => (
          <SelectItem key={l} value={l}>
            {l}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}

function TextsEditor({
  keys,
  kinds,
  look,
  locale,
  onLocale,
  onChange,
}: {
  keys: string[];
  /** the configured feedback kinds, labelled per locale under `kinds` */
  kinds: string[];
  look: Look;
  locale: string;
  onLocale: (l: string) => void;
  onChange: (c: Partial<Look>) => void;
}) {
  const [add, setAdd] = useState("");
  const builtin = strings(locale);
  const base = builtin as unknown as Record<string, string>;
  const mine = (look.strings?.[locale] ?? {}) as Record<string, string>;
  const myKinds = (mine.kinds ?? {}) as unknown as Record<string, string>;
  // an emptied text goes back to the built-in one: the key (and an emptied locale) is dropped
  const setText = (k: string, v: string | Record<string, string>) => {
    const { [k]: _, ...rest } = mine;
    const { [locale]: __, ...others } = look.strings ?? {};
    const next = v === "" ? rest : { ...mine, [k]: v };
    onChange({ strings: Object.keys(next).length ? { ...others, [locale]: next } : others });
  };
  const setKind = (k: string, v: string) => {
    const { [k]: _, ...rest } = myKinds;
    const next = v === "" ? rest : { ...myKinds, [k]: v };
    setText("kinds", Object.keys(next).length ? next : "");
  };
  const tagOk = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})?$/.test(add);
  return (
    <>
      <div className="flex flex-wrap items-center gap-2">
        <LocaleSelect value={locale} onChange={onLocale} look={look} />
        <Input
          aria-label={t("widgets.add_locale")}
          placeholder="pt-BR"
          className="w-28 font-mono"
          value={add}
          maxLength={12}
          aria-invalid={(add !== "" && !tagOk) || undefined}
          onChange={(e) => setAdd(e.target.value.trim())}
          onKeyDown={(e) => {
            if (e.key === "Enter" && tagOk) {
              e.preventDefault();
              onLocale(add);
              setAdd("");
            }
          }}
        />
      </div>
      {keys.map((k) => {
        const field = {
          id: `tx-${k}`,
          maxLength: 300,
          value: mine[k] ?? "",
          placeholder: base[k],
          onChange: (e: ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
            setText(k, e.target.value),
        };
        return (
          <div key={k} className="flex flex-col gap-1.5">
            <label htmlFor={field.id} className="font-medium text-muted-foreground text-sm">
              {t(`widgets.t_${k}` as MessageKey)}
            </label>
            {/* the size says how much to write: the long default texts get a two-line box */}
            {base[k]?.length > 48 ? <Textarea rows={2} {...field} /> : <Input {...field} />}
          </div>
        );
      })}
      {kinds.map((k) => (
        <div key={`kind-${k}`} className="flex flex-col gap-1.5">
          <label htmlFor={`tx-kind-${k}`} className="font-medium text-muted-foreground text-sm">
            {t("widgets.t_kind", { kind: k })}
          </label>
          <Input
            id={`tx-kind-${k}`}
            maxLength={40}
            value={myKinds[k] ?? ""}
            placeholder={kindLabel(builtin, k)}
            onChange={(e) => setKind(k, e.target.value)}
          />
        </div>
      ))}
    </>
  );
}
