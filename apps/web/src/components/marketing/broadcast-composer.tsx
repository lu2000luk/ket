// The broadcast composer (22 §27): one page with four steps (Audience, Content, A/B test, Schedule) beside a sticky
// summary rail (the live count, reach, split, ETA and what still blocks sending). The block is edited locally and
// saved with `broadcasts.update`; the estimate follows every edit (debounced); "Review and send" saves, dry-runs
// `broadcasts.schedule` and asks for confirmation with the numbers.
import { Link, useNavigate } from "@tanstack/react-router";
import { CircleAlert, Monitor, Plus, Send, Smartphone, X } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { SuggestField } from "@/components/insights/fields";
import { useVocab } from "@/components/insights/vocab";
import { AudienceBuilder, ReachTable } from "@/components/marketing/broadcast-audience";
import { MessagePreview } from "@/components/marketing/message-preview";
import { F, label, TemplatePicker, useScope } from "@/components/marketing/shared";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Panel, SectionHeader } from "@/components/page";
import { useSave } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { Slider } from "@/components/ui/slider";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import {
  AB_DEFAULTS,
  type AbMode,
  addVariant,
  type Block,
  type BlockEstimate,
  blockIssues,
  FALLBACKS,
  type Fallback,
  GUARDRAILS,
  type Guardrail,
  HOUR_MS,
  METRICS,
  type Metric,
  PARTS,
  pctOf,
  removeVariant,
  setMode,
  TIME_MODES,
  type TimeMode,
  type Variant,
} from "@/lib/broadcasts";
import { useDebounced } from "@/lib/data";
import { formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  type Broadcast,
  CHANNELS,
  type Channel,
  type Connection,
  formatMs,
  type InAppMessage,
  type Preview,
  type Topic,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

export const REPEATS = ["none", "daily", "weekly", "monthly"] as const;
export type Repeat = (typeof REPEATS)[number];
export const rruleOf = (r: Repeat) => (r === "none" ? undefined : `rrule:FREQ=${r.toUpperCase()}`);
export const repeatOf = (rrule: string | null): Repeat =>
  (REPEATS.find((r) => rruleOf(r) === rrule) ?? "none") as Repeat;

/** `datetime-local` value of an ISO time in the browser's zone. */
export const localInput = (iso: string | null) => {
  if (!iso) return "";
  const d = new Date(iso);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};

export interface When {
  now: boolean;
  at: string;
  repeat: Repeat;
}

const STO_WINDOWS = [6, 12, 24, 48, 72, 168];

/** The live estimate of a block: debounced 400 ms, the last result kept while the next one loads. */
export function useEstimate(block: Block) {
  const { project, env } = useScope();
  const input = useDebounced(block, 400);
  return useOpQuery<BlockEstimate>(
    "broadcasts.estimate",
    { env_id: env.id, broadcast: input },
    {
      enabled: can(project, "messaging:read") && input.audience.include.length > 0,
      placeholderData: (prev) => prev,
      staleTime: 60_000,
      retry: false,
    },
  );
}

export function Composer({
  broadcast: b,
  block,
  setBlock,
  when,
  setWhen,
  dirty,
  write,
}: {
  broadcast: Broadcast;
  block: Block;
  setBlock: (b: Block) => void;
  when: When;
  setWhen: (w: When) => void;
  dirty: boolean;
  write: boolean;
}) {
  const est = useEstimate(block);
  const estimate = block.audience.include.length > 0 ? est.data : undefined;
  return (
    <div className="grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px] lg:items-start">
      <div className="flex min-w-0 flex-col gap-8">
        <Step n={1} title={t("bc.step_audience")}>
          <AudienceBuilder
            audience={block.audience}
            onChange={(audience) => setBlock({ ...block, audience })}
            estimate={estimate}
            pending={est.isFetching}
            readOnly={!write}
          />
          <ReachTable estimate={estimate} pending={est.isFetching} />
          {est.isError && <ErrorFix error={est.error} />}
        </Step>
        <Step n={2} title={t("bc.step_content")}>
          <ContentStep
            broadcast={b}
            block={block}
            setBlock={setBlock}
            write={write}
            dirty={dirty}
          />
        </Step>
        <Step n={3} title={t("bc.step_test")}>
          <TestStep block={block} setBlock={setBlock} write={write} />
        </Step>
        <Step n={4} title={t("bc.step_schedule")}>
          <ScheduleStep
            block={block}
            setBlock={setBlock}
            when={when}
            setWhen={setWhen}
            write={write}
          />
        </Step>
      </div>
      <aside className="order-first lg:sticky lg:top-6 lg:order-none">
        <SummaryRail block={block} estimate={estimate} pending={est.isFetching} when={when} />
      </aside>
    </div>
  );
}

function Step({ n, title, children }: { n: number; title: string; children: ReactNode }) {
  return (
    <section aria-label={title} className="flex min-w-0 flex-col gap-3">
      <SectionHeader
        title={
          <span className="inline-flex items-center gap-2">
            <span className="inline-flex size-5 items-center justify-center rounded-full bg-muted text-micro text-muted-foreground tabular-nums">
              {n}
            </span>
            {title}
          </span>
        }
      />
      <Panel className="flex min-w-0 flex-col gap-5 p-4">{children}</Panel>
    </section>
  );
}

// --- content --------------------------------------------------------------------------------------------------------

function ContentStep({
  broadcast: b,
  block,
  setBlock,
  write,
  dirty,
}: {
  broadcast: Broadcast;
  block: Block;
  setBlock: (b: Block) => void;
  write: boolean;
  dirty: boolean;
}) {
  const { project, env } = useScope();
  const [channel, setChannel] = useState<Channel>(block.channels[0]?.channel ?? "email");
  const [variant, setVariant] = useState(block.variants[0]?.key ?? "a");
  const conns = useOpQuery<{ connections: Connection[] }>(
    "channels.list",
    { env_id: env.id, limit: 200 },
    { enabled: can(project, "messaging:read"), staleTime: 60_000 },
  );
  const topics = useOpQuery<{ topics: Topic[] }>("topics.list", {
    project_id: project.id,
    limit: 200,
  });
  const ch = block.channels.find((c) => c.channel === channel) ?? block.channels[0];
  const v = block.variants.find((x) => x.key === variant) ?? block.variants[0];
  const unused = CHANNELS.filter((c) => !block.channels.some((x) => x.channel === c));
  useEffect(() => {
    if (!block.channels.some((c) => c.channel === channel) && block.channels[0])
      setChannel(block.channels[0].channel);
  }, [block.channels, channel]);

  const setChannels = (channels: Block["channels"]) => setBlock({ ...block, channels });
  const setVariantContent = (patch: Partial<NonNullable<Variant["content"][Channel]>>) =>
    setBlock({
      ...block,
      variants: block.variants.map((x) =>
        x.key === v.key
          ? { ...x, content: { ...x.content, [channel]: { ...x.content[channel], ...patch } } }
          : x,
      ),
    });
  const content = v?.content[channel] ?? {};

  return (
    <div className="flex min-w-0 flex-col gap-4">
      <div className="flex min-w-0 flex-wrap items-center justify-between gap-2">
        <Tabs value={channel} onValueChange={(c) => setChannel(c as Channel)} className="min-w-0">
          <TabsList aria-label={t("bc.channels")}>
            {block.channels.map((c, i) => (
              <TabsTab key={c.channel} value={c.channel}>
                {block.channels.length > 1 && block.delivery === "first_reachable" && (
                  <span className="text-micro text-muted-foreground tabular-nums">{i + 1}</span>
                )}
                {label("channel", c.channel)}
              </TabsTab>
            ))}
          </TabsList>
        </Tabs>
        <div className="flex items-center gap-2">
          {write && ch && block.channels.length > 1 && (
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("bc.remove_channel", { channel: label("channel", ch.channel) })}
              onClick={() => setChannels(block.channels.filter((c) => c.channel !== ch.channel))}
            >
              <X aria-hidden />
            </Button>
          )}
          {block.channels.length > 1 && (
            <Choice
              label={t("bc.delivery")}
              size="sm"
              value={block.delivery}
              onChange={(d) => setBlock({ ...block, delivery: d as Block["delivery"] })}
              options={[
                { value: "first_reachable", label: t("bc.delivery_first_reachable") },
                { value: "all", label: t("bc.delivery_all") },
              ]}
            />
          )}
          {write && unused.length > 0 && block.channels.length < 5 && (
            <Menu>
              <MenuTrigger render={<Button variant="outline" size="sm" />}>
                <Plus aria-hidden />
                {t("bc.add_channel")}
              </MenuTrigger>
              <MenuPopup align="end">
                {unused.map((c) => (
                  <MenuItem
                    key={c}
                    onClick={() => {
                      setChannels([...block.channels, { channel: c }]);
                      setChannel(c);
                    }}
                  >
                    {label("channel", c)}
                  </MenuItem>
                ))}
              </MenuPopup>
            </Menu>
          )}
        </div>
      </div>
      {ch && (
        <div className="grid min-w-0 gap-4 sm:grid-cols-2">
          {ch.channel !== "in_app" && (
            <F label={t("bc.connection")}>
              <Choice
                label={t("bc.connection")}
                className="w-full"
                value={ch.connection ?? ""}
                onChange={(id) =>
                  setChannels(
                    block.channels.map((c) =>
                      c.channel === ch.channel ? { ...c, connection: id || undefined } : c,
                    ),
                  )
                }
                options={[
                  { value: "", label: t("bc.default_connection") },
                  ...(conns.data?.connections ?? [])
                    .filter((c) => c.channel === ch.channel)
                    .map((c) => ({ value: c.id, label: c.name })),
                ]}
              />
            </F>
          )}
          <F label={t("mk.topic")}>
            <Choice
              label={t("mk.topic")}
              className="w-full"
              value={ch.topic ?? ""}
              onChange={(tp) =>
                setChannels(
                  block.channels.map((c) =>
                    c.channel === ch.channel ? { ...c, topic: tp || undefined } : c,
                  ),
                )
              }
              options={[
                { value: "", label: t("bc.template_topic") },
                ...(topics.data?.topics ?? []).map((tp) => ({ value: tp.key, label: tp.name })),
              ]}
            />
          </F>
        </div>
      )}
      <div className="flex min-w-0 flex-wrap items-center gap-2 border-t pt-4">
        <Tabs value={v?.key} onValueChange={(k) => setVariant(String(k))}>
          <TabsList variant="segmented" aria-label={t("bc.variants")}>
            {block.variants.map((x) => (
              <TabsTab key={x.key} value={x.key}>
                {x.name || x.key.toUpperCase()}
              </TabsTab>
            ))}
          </TabsList>
        </Tabs>
        {write && v && block.variants.length > 1 && (
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label={t("bc.remove_variant", { name: v.name || v.key.toUpperCase() })}
            onClick={() => {
              const next = removeVariant(block, v.key);
              setBlock(next);
              setVariant(next.variants[0].key);
            }}
          >
            <X aria-hidden />
          </Button>
        )}
        {write && block.variants.length < 8 && (
          <Button
            variant="ghost"
            size="sm"
            onClick={() => {
              const next = addVariant(block);
              setBlock(next);
              setVariant(next.variants[next.variants.length - 1].key);
            }}
          >
            <Plus aria-hidden />
            {t("bc.add_variant")}
          </Button>
        )}
      </div>
      {v && (
        <div className="grid min-w-0 gap-4 sm:grid-cols-2">
          <F label={t("bc.variant_name")}>
            <Input
              value={v.name ?? ""}
              readOnly={!write}
              maxLength={80}
              onChange={(e) =>
                setBlock({
                  ...block,
                  variants: block.variants.map((x) =>
                    x.key === v.key ? { ...x, name: e.target.value } : x,
                  ),
                })
              }
            />
          </F>
          {channel === "in_app" ? (
            <F label={t("bc.in_app_message")}>
              <InAppPicker
                value={content.message ?? null}
                onChange={(message) => setVariantContent({ message: message ?? undefined })}
              />
            </F>
          ) : (
            <F label={t("mk.template")}>
              <TemplatePicker
                value={content.template ?? null}
                channel={channel}
                onChange={(template) => setVariantContent({ template: template ?? undefined })}
              />
            </F>
          )}
          {channel !== "in_app" && (
            <div className="sm:col-span-2">
              <OptionalFields>
                <OptionalField
                  label={t("bc.vars")}
                  set={Object.keys(content.vars ?? {}).length > 0}
                >
                  <VarRows
                    vars={(content.vars ?? {}) as Record<string, unknown>}
                    readOnly={!write}
                    onChange={(vars) => setVariantContent({ vars })}
                  />
                </OptionalField>
                <OptionalField label={t("bc.locale")} set={!!content.locale}>
                  <F label={t("bc.locale")}>
                    <Input
                      className="w-40 font-mono"
                      value={content.locale ?? ""}
                      placeholder="de"
                      readOnly={!write}
                      onChange={(e) => setVariantContent({ locale: e.target.value || undefined })}
                    />
                  </F>
                </OptionalField>
              </OptionalFields>
            </div>
          )}
        </div>
      )}
      {v && channel !== "in_app" && content.template && (
        <VariantPreview
          broadcast={b}
          template={content.template}
          vars={content.vars}
          locale={content.locale}
          channel={channel}
          variant={v.key}
          dirty={dirty}
        />
      )}
    </div>
  );
}

function InAppPicker({
  value,
  onChange,
}: {
  value: string | null;
  onChange: (v: string | null) => void;
}) {
  const { env } = useScope();
  const q = useOpQuery<{ messages: InAppMessage[] }>("in_app.list", { env_id: env.id, limit: 200 });
  const options = (q.data?.messages ?? []).map((m) => ({
    value: m.key,
    label: m.key,
    hint: label("kind", m.kind),
  }));
  return (
    <Picker
      label={t("bc.in_app_message")}
      className="w-full"
      placeholder={t("bc.pick_in_app")}
      options={options}
      value={value}
      onChange={onChange}
    />
  );
}

function VarRows({
  vars,
  readOnly,
  onChange,
}: {
  vars: Record<string, unknown>;
  readOnly?: boolean;
  onChange: (v: Record<string, unknown>) => void;
}) {
  const rows = Object.entries(vars);
  const put = (i: number, k: string, val: string) =>
    onChange(Object.fromEntries(rows.map(([rk, rv], j) => (j === i ? [k, val] : [rk, rv]))));
  return (
    <fieldset className="flex min-w-0 flex-col gap-2">
      <legend className="mb-1 font-medium text-body text-muted-foreground">{t("bc.vars")}</legend>
      {rows.map(([k, val], i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: positional rows; the key is editable
        <div key={i} className="flex min-w-0 items-center gap-2">
          <Input
            aria-label={t("bc.var_name")}
            className="w-44 font-mono"
            value={k}
            readOnly={readOnly}
            onChange={(e) => put(i, e.target.value, String(val ?? ""))}
          />
          <Input
            aria-label={t("bc.var_value")}
            className="min-w-0 flex-1"
            value={String(val ?? "")}
            readOnly={readOnly}
            onChange={(e) => put(i, k, e.target.value)}
          />
          {!readOnly && (
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("bc.remove_var", { name: k })}
              onClick={() => onChange(Object.fromEntries(rows.filter((_, j) => j !== i)))}
            >
              <X aria-hidden />
            </Button>
          )}
        </div>
      ))}
      {!readOnly && (
        <Button
          variant="ghost"
          size="xs"
          className="self-start"
          onClick={() => onChange({ ...vars, [`var${rows.length + 1}`]: "" })}
        >
          <Plus aria-hidden />
          {t("bc.add_var")}
        </Button>
      )}
    </fieldset>
  );
}

type View = "desktop" | "mobile" | "text";

/** The variant's template rendered with its vars for a sample user (or the one typed), per locale and device. */
function VariantPreview({
  broadcast: b,
  template,
  vars,
  locale,
  channel,
  variant,
  dirty,
}: {
  broadcast: Broadcast;
  template: string;
  vars: Record<string, unknown> | undefined;
  locale: string | undefined;
  channel: Channel;
  variant: string;
  dirty: boolean;
}) {
  const { project, env } = useScope();
  const [view, setView] = useState<View>("desktop");
  const [as, setAs] = useState("");
  const [loc, setLoc] = useState(locale ?? "");
  // debounced as text: a fresh object each render would restart the timer forever
  const input = JSON.parse(
    useDebounced(
      JSON.stringify({
        env_id: env.id,
        key: template,
        ...(vars && Object.keys(vars).length ? { vars } : {}),
        ...(loc || locale ? { locale: loc || locale } : {}),
        ...(as.trim()
          ? as.trim().startsWith("usr_")
            ? { user_id: as.trim() }
            : { app_id: as.trim() }
          : {}),
      }),
      400,
    ),
  ) as Record<string, unknown>;
  const q = useOpQuery<Preview>("templates.render_preview", input, {
    enabled: can(project, "messaging:write"),
    placeholderData: (prev) => prev,
    staleTime: Number.POSITIVE_INFINITY,
  });
  const test = useSave<{ to: string | null; ok: boolean; error: string | null }>(
    "broadcasts.send_test",
    undefined,
    t("bc.test_sent"),
  );
  return (
    <Panel className="flex min-w-0 flex-col">
      <div className="flex flex-wrap items-center justify-between gap-2 border-b px-3 py-2">
        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <Input
            aria-label={t("mk.preview_as")}
            placeholder={t("mk.preview_as_placeholder")}
            value={as}
            className="h-7 w-48 font-mono text-meta"
            onChange={(e) => setAs(e.target.value)}
          />
          <Input
            aria-label={t("bc.locale")}
            placeholder={locale || "en"}
            value={loc}
            className="h-7 w-20 font-mono text-meta"
            onChange={(e) => setLoc(e.target.value)}
          />
        </div>
        <div className="flex items-center gap-2">
          {channel === "email" && (
            <Tabs value={view} onValueChange={(x) => setView(x as View)}>
              <TabsList variant="segmented" aria-label={t("mk.preview_view")}>
                <TabsTab value="desktop" aria-label={t("mk.view_desktop")}>
                  <Monitor aria-hidden />
                </TabsTab>
                <TabsTab value="mobile" aria-label={t("mk.view_mobile")}>
                  <Smartphone aria-hidden />
                </TabsTab>
                <TabsTab value="text">{t("mk.view_text")}</TabsTab>
              </TabsList>
            </Tabs>
          )}
          {can(project, "messaging:write") && (
            <Button
              variant="outline"
              size="sm"
              disabled={dirty}
              title={dirty ? t("bc.save_first") : undefined}
              loading={test.isPending}
              onClick={() =>
                test.mutate({
                  env_id: env.id,
                  id: b.id,
                  variant,
                  channel,
                  ...(loc ? { locale: loc } : {}),
                })
              }
            >
              <Send aria-hidden />
              {t("bc.send_test")}
            </Button>
          )}
        </div>
      </div>
      {q.data ? (
        <MessagePreview
          preview={q.data}
          view={channel === "email" ? view : "text"}
          stale={q.isFetching}
        />
      ) : (
        <div className="p-4">
          <Skeleton className="h-64 w-full" />
        </div>
      )}
    </Panel>
  );
}

// --- A/B test -------------------------------------------------------------------------------------------------------

function TestStep({
  block,
  setBlock,
  write,
}: {
  block: Block;
  setBlock: (b: Block) => void;
  write: boolean;
}) {
  const { project, env } = useScope();
  const vocab = useVocab(project, env);
  const ab = block.ab;
  const setAb = (p: Partial<Block["ab"]>) => setBlock({ ...block, ab: { ...ab, ...p } });
  const two = block.variants.length > 1;
  const testPct = Math.round(((ab.test_fraction ?? AB_DEFAULTS.test_fraction) / PARTS) * 100);
  const holdPct = Math.round((block.holdout.fraction / PARTS) * 100);
  const sum = block.variants.reduce((s, x) => s + x.weight, 0);
  const g = block.goal;
  return (
    <div className="flex min-w-0 flex-col gap-5">
      <div className="flex min-w-0 flex-wrap items-center gap-3">
        <Tabs value={ab.mode} onValueChange={(m) => write && setBlock(setMode(block, m as AbMode))}>
          <TabsList variant="segmented" aria-label={t("bc.ab_mode")}>
            <TabsTab value="off">{t("bc.mode_off")}</TabsTab>
            <TabsTab value="split" disabled={!two}>
              {t("bc.mode_split")}
            </TabsTab>
            <TabsTab value="test_then_winner" disabled={!two}>
              {t("bc.mode_test_then_winner")}
            </TabsTab>
          </TabsList>
        </Tabs>
        {!two && <span className="text-meta text-muted-foreground">{t("bc.needs_two")}</span>}
      </div>
      {ab.mode !== "off" && (
        <fieldset className="flex min-w-0 flex-col gap-2">
          <legend className="mb-1 font-medium text-body">{t("bc.weights")}</legend>
          <ul className="flex flex-col gap-2">
            {block.variants.map((x) => (
              <li key={x.key} className="flex min-w-0 items-center gap-3">
                <span className="w-32 truncate text-body">{x.name || x.key.toUpperCase()}</span>
                <Input
                  type="number"
                  min={0}
                  max={100}
                  step={0.1}
                  aria-label={t("bc.weight_of", { name: x.name || x.key.toUpperCase() })}
                  className="w-24 tabular-nums"
                  value={Math.round((x.weight / PARTS) * 1000) / 10}
                  readOnly={!write}
                  onChange={(e) =>
                    setBlock({
                      ...block,
                      variants: block.variants.map((y) =>
                        y.key === x.key
                          ? { ...y, weight: Math.round(Number(e.target.value) * 1000) }
                          : y,
                      ),
                    })
                  }
                />
                <span className="text-meta text-muted-foreground">%</span>
              </li>
            ))}
          </ul>
          {sum !== PARTS && (
            <p className="text-meta text-destructive-foreground">
              {t("bc.weights_sum", { pct: pctOf(sum) })}
            </p>
          )}
        </fieldset>
      )}
      {ab.mode === "test_then_winner" && (
        <div className="grid min-w-0 gap-4 sm:grid-cols-2">
          <F label={t("bc.test_size", { pct: testPct })} hint={t("bc.test_size_hint")}>
            <Slider
              min={1}
              max={50}
              step={1}
              value={testPct}
              disabled={!write}
              getAriaLabel={() => t("bc.test_size_label")}
              onValueChange={(x) => setAb({ test_fraction: (Array.isArray(x) ? x[0] : x) * 1000 })}
              className="min-w-0 [&_[data-slot=slider-control]]:min-w-0"
            />
          </F>
          <F label={t("bc.metric")}>
            <Choice
              label={t("bc.metric")}
              className="w-full"
              value={ab.metric ?? AB_DEFAULTS.metric}
              onChange={(m) => setAb({ metric: m as Metric })}
              options={METRICS.map((m) => ({ value: m, label: t(`bc.metric_${m}` as MessageKey) }))}
            />
          </F>
          <F label={t("bc.decide_after")}>
            <div className="flex items-center gap-2">
              <Input
                type="number"
                min={1}
                max={168}
                className="w-24 tabular-nums"
                value={(ab.decide_after_ms ?? AB_DEFAULTS.decide_after_ms) / HOUR_MS}
                readOnly={!write}
                onChange={(e) =>
                  setAb({ decide_after_ms: Math.max(1, Number(e.target.value)) * HOUR_MS })
                }
              />
              <span className="text-meta text-muted-foreground">{t("bc.hours")}</span>
            </div>
          </F>
          <F label={t("bc.fallback")}>
            <Choice
              label={t("bc.fallback")}
              className="w-full"
              value={ab.fallback ?? AB_DEFAULTS.fallback}
              onChange={(f) => setAb({ fallback: f as Fallback })}
              options={FALLBACKS.map((f) => ({
                value: f,
                label: t(`bc.fallback_${f}` as MessageKey),
              }))}
            />
          </F>
          <F label={t("bc.guardrails")} wide>
            <div className="flex flex-wrap gap-4">
              {GUARDRAILS.map((gr) => {
                const on = (ab.guardrails ?? AB_DEFAULTS.guardrails).includes(gr);
                return (
                  // biome-ignore lint/a11y/noLabelWithoutControl: the checkbox inside is the control
                  <label key={gr} className="flex items-center gap-2 text-body">
                    <Checkbox
                      checked={on}
                      disabled={!write}
                      onCheckedChange={(c) => {
                        const cur = ab.guardrails ?? AB_DEFAULTS.guardrails;
                        setAb({
                          guardrails: (c
                            ? [...cur, gr]
                            : cur.filter((x) => x !== gr)) as Guardrail[],
                        });
                      }}
                    />
                    {t(`bc.metric_${gr}` as MessageKey)}
                  </label>
                );
              })}
            </div>
          </F>
          <div className="sm:col-span-2">
            <OptionalFields>
              <OptionalField
                label={t("bc.min_per_variant")}
                set={
                  ab.min_per_variant != null && ab.min_per_variant !== AB_DEFAULTS.min_per_variant
                }
              >
                <F label={t("bc.min_per_variant")}>
                  <Input
                    type="number"
                    min={0}
                    className="w-32 tabular-nums"
                    placeholder={String(AB_DEFAULTS.min_per_variant)}
                    value={ab.min_per_variant ?? ""}
                    onChange={(e) =>
                      setAb({
                        min_per_variant: e.target.value ? Number(e.target.value) : undefined,
                      })
                    }
                  />
                </F>
              </OptionalField>
              <OptionalField
                label={t("bc.threshold")}
                set={ab.threshold != null && ab.threshold !== AB_DEFAULTS.threshold}
              >
                <F label={t("bc.threshold")} hint={t("bc.threshold_hint")}>
                  <Input
                    type="number"
                    min={50}
                    max={99.9}
                    step={0.1}
                    className="w-32 tabular-nums"
                    placeholder="95"
                    value={ab.threshold != null ? Math.round(ab.threshold * 1000) / 10 : ""}
                    onChange={(e) =>
                      setAb({
                        threshold: e.target.value ? Number(e.target.value) / 100 : undefined,
                      })
                    }
                  />
                </F>
              </OptionalField>
            </OptionalFields>
          </div>
        </div>
      )}
      <div className="grid min-w-0 gap-4 border-t pt-4 sm:grid-cols-2">
        <F label={t("bc.holdout", { pct: holdPct })} hint={t("bc.holdout_hint")}>
          <Slider
            min={0}
            max={50}
            step={1}
            value={holdPct}
            disabled={!write}
            getAriaLabel={() => t("bc.holdout_label")}
            onValueChange={(x) =>
              setBlock({ ...block, holdout: { fraction: (Array.isArray(x) ? x[0] : x) * 1000 } })
            }
            className="min-w-0 [&_[data-slot=slider-control]]:min-w-0"
          />
        </F>
        <div className="flex min-w-0 flex-col gap-3">
          <div className="flex items-center justify-between gap-2">
            <span className="font-medium text-body text-muted-foreground">{t("bc.goal")}</span>
            {write &&
              (g ? (
                <Button
                  variant="ghost"
                  size="xs"
                  onClick={() => setBlock({ ...block, goal: null })}
                >
                  {t("bc.remove_goal")}
                </Button>
              ) : (
                <Button
                  variant="outline"
                  size="xs"
                  onClick={() =>
                    setBlock({
                      ...block,
                      goal: { event: "", within_ms: 7 * 24 * HOUR_MS, revenue: "none" },
                    })
                  }
                >
                  <Plus aria-hidden />
                  {t("bc.add_goal")}
                </Button>
              ))}
          </div>
          {g && (
            <div className="grid min-w-0 gap-3 sm:grid-cols-2">
              <SuggestField
                label={t("bc.goal_event")}
                value={g.event}
                items={vocab.events}
                icons={vocab.eventIcons}
                onChange={(event) => setBlock({ ...block, goal: { ...g, event } })}
                className="sm:col-span-2"
              />
              <F label={t("bc.goal_within")}>
                <div className="flex items-center gap-2">
                  <Input
                    type="number"
                    min={1}
                    max={365}
                    className="w-20 tabular-nums"
                    value={Math.round((g.within_ms ?? 7 * 24 * HOUR_MS) / (24 * HOUR_MS))}
                    onChange={(e) =>
                      setBlock({
                        ...block,
                        goal: {
                          ...g,
                          within_ms: Math.max(1, Number(e.target.value)) * 24 * HOUR_MS,
                        },
                      })
                    }
                  />
                  <span className="text-meta text-muted-foreground">{t("bc.days")}</span>
                </div>
              </F>
              <F label={t("bc.goal_revenue")}>
                <Choice
                  label={t("bc.goal_revenue")}
                  className="w-full"
                  value={
                    g.revenue === "none" || g.revenue === "revenue_table" || !g.revenue
                      ? (g.revenue ?? "none")
                      : "prop"
                  }
                  onChange={(r) =>
                    setBlock({
                      ...block,
                      goal: { ...g, revenue: r === "prop" ? "properties.amount" : r },
                    })
                  }
                  options={[
                    { value: "none", label: t("bc.revenue_none") },
                    { value: "revenue_table", label: t("bc.revenue_table") },
                    { value: "prop", label: t("bc.revenue_prop") },
                  ]}
                />
              </F>
              {g.revenue && g.revenue !== "none" && g.revenue !== "revenue_table" && (
                <F label={t("bc.revenue_path")}>
                  <Input
                    className="font-mono"
                    value={g.revenue}
                    onChange={(e) =>
                      setBlock({ ...block, goal: { ...g, revenue: e.target.value } })
                    }
                  />
                </F>
              )}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}

// --- schedule -------------------------------------------------------------------------------------------------------

function ScheduleStep({
  block,
  setBlock,
  when,
  setWhen,
  write,
}: {
  block: Block;
  setBlock: (b: Block) => void;
  when: When;
  setWhen: (w: When) => void;
  write: boolean;
}) {
  const s = block.schedule;
  const setS = (p: Partial<Block["schedule"]>) => setBlock({ ...block, schedule: { ...s, ...p } });
  const windowH = Math.round((s.sto?.window_ms ?? 24 * HOUR_MS) / HOUR_MS);
  return (
    <div className="flex min-w-0 flex-col gap-5">
      <div className="flex min-w-0 flex-wrap items-end gap-3">
        <Tabs
          value={when.now ? "now" : "at"}
          onValueChange={(x) => setWhen({ ...when, now: x === "now" })}
        >
          <TabsList variant="segmented" aria-label={t("bc.when")}>
            <TabsTab value="now">{t("bc.when_now")}</TabsTab>
            <TabsTab value="at">{t("bc.when_at")}</TabsTab>
          </TabsList>
        </Tabs>
        {!when.now && (
          <Input
            type="datetime-local"
            aria-label={t("bc.send_at")}
            className="w-56"
            value={when.at}
            readOnly={!write}
            onChange={(e) => setWhen({ ...when, at: e.target.value })}
          />
        )}
        <Choice
          label={t("mk.repeat")}
          value={when.repeat}
          onChange={(r) => setWhen({ ...when, repeat: r as Repeat })}
          options={REPEATS.map((r) => ({ value: r, label: t(`mk.repeat_${r}` as MessageKey) }))}
        />
      </div>
      {when.repeat !== "none" && block.ab.mode === "test_then_winner" && (
        // biome-ignore lint/a11y/noLabelWithoutControl: the switch inside is the control
        <label className="flex items-center gap-2 text-body">
          <Switch
            checked={!!block.ab.reuse_winner}
            disabled={!write}
            onCheckedChange={(c) => setBlock({ ...block, ab: { ...block.ab, reuse_winner: !!c } })}
          />
          {t("bc.reuse_winner")}
        </label>
      )}
      <div className="flex min-w-0 flex-col gap-3 border-t pt-4">
        <span className="font-medium text-body text-muted-foreground">{t("bc.send_time")}</span>
        <Tabs value={s.time} onValueChange={(x) => write && setS({ time: x as TimeMode })}>
          <TabsList variant="segmented" aria-label={t("bc.send_time")}>
            {TIME_MODES.map((m) => (
              <TabsTab key={m} value={m}>
                {t(`bc.time_${m}` as MessageKey)}
              </TabsTab>
            ))}
          </TabsList>
        </Tabs>
        <p className="text-meta text-muted-foreground">
          {t(`bc.time_${s.time}_hint` as MessageKey)}
        </p>
        {s.time === "sto" && (
          <div className="grid min-w-0 gap-4 sm:grid-cols-3">
            <F label={t("bc.sto_window")}>
              <Choice
                label={t("bc.sto_window")}
                className="w-full"
                value={String(windowH)}
                onChange={(h) => setS({ sto: { ...s.sto, window_ms: Number(h) * HOUR_MS } })}
                options={STO_WINDOWS.map((h) => ({
                  value: String(h),
                  label: formatMs(h * HOUR_MS) ?? `${h} h`,
                }))}
              />
            </F>
            <F label={t("bc.sto_min_signals")}>
              <Input
                type="number"
                min={1}
                className="w-24 tabular-nums"
                placeholder="3"
                value={s.sto?.min_signals ?? ""}
                onChange={(e) =>
                  setS({
                    sto: {
                      ...s.sto,
                      min_signals: e.target.value ? Number(e.target.value) : undefined,
                    },
                  })
                }
              />
            </F>
            <F label={t("bc.sto_fallback")}>
              <Choice
                label={t("bc.sto_fallback")}
                className="w-full"
                value={s.sto?.fallback ?? "audience_best"}
                onChange={(f) => setS({ sto: { ...s.sto, fallback: f as "audience_best" | "at" } })}
                options={[
                  { value: "audience_best", label: t("bc.sto_audience_best") },
                  { value: "at", label: t("bc.sto_at") },
                ]}
              />
            </F>
          </div>
        )}
      </div>
      <OptionalFields>
        <OptionalField label={t("bc.throttle")} set={s.throttle_per_min != null}>
          <F label={t("bc.throttle")} hint={t("bc.throttle_hint")}>
            <Input
              type="number"
              min={1}
              className="w-32 tabular-nums"
              value={s.throttle_per_min ?? ""}
              readOnly={!write}
              onChange={(e) =>
                setS({ throttle_per_min: e.target.value ? Number(e.target.value) : null })
              }
            />
          </F>
        </OptionalField>
      </OptionalFields>
    </div>
  );
}

// --- summary rail ---------------------------------------------------------------------------------------------------

export function SummaryRail({
  block,
  estimate: e,
  pending,
  when,
}: {
  block: Block;
  estimate: BlockEstimate | undefined;
  pending: boolean;
  when: When;
}) {
  const issues = blockIssues(block);
  const names = Object.fromEntries(
    block.variants.map((v) => [v.key, v.name || v.key.toUpperCase()]),
  );
  return (
    <Panel className="flex min-w-0 flex-col divide-y" aria-label={t("bc.summary")}>
      {!e && pending ? (
        // recipients, channels and the split arrive together
        <div role="status" aria-busy="true" aria-label={t("state.loading")} className="h-52 p-4">
          <Skeleton className="mt-5 h-8 w-24" />
        </div>
      ) : (
        <>
          <div className="flex flex-col gap-1 p-4" aria-live="polite">
            <span className="font-medium text-meta text-muted-foreground">
              {t("bc.recipients")}
            </span>
            {e ? (
              <span
                className={cn("text-kpi tabular-nums transition-opacity", pending && "opacity-70")}
              >
                {formatNumber(e.audience)}
              </span>
            ) : (
              <span className="text-kpi text-muted-foreground">—</span>
            )}
            {e?.first_reachable && (
              <ul className="mt-1 flex flex-col gap-0.5 text-meta">
                {e.first_reachable.map((r) => (
                  <li key={r.channel} className="flex justify-between gap-2 tabular-nums">
                    <span className="text-muted-foreground">
                      {r.channel === "none" ? t("bc.unreachable") : label("channel", r.channel)}
                    </span>
                    {formatNumber(r.recipients)}
                  </li>
                ))}
              </ul>
            )}
          </div>
          {e && (
            <div className="flex flex-col gap-2 p-4">
              <span className="font-medium text-meta text-muted-foreground">{t("bc.split")}</span>
              <SplitBar estimate={e} names={names} />
            </div>
          )}
        </>
      )}
      <div className="flex flex-col gap-1.5 p-4 text-body">
        <Row k={t("bc.when")}>
          {when.now
            ? t("bc.when_now")
            : when.at
              ? formatDateTime(new Date(when.at).toISOString())
              : "—"}
        </Row>
        {when.repeat !== "none" && (
          <Row k={t("mk.repeat")}>{t(`mk.repeat_${when.repeat}` as MessageKey)}</Row>
        )}
        <Row k={t("bc.send_time")}>{t(`bc.time_${block.schedule.time}` as MessageKey)}</Row>
        <Row k={t("bc.eta")}>{e ? (formatMs(e.eta_seconds * 1000) ?? "—") : "—"}</Row>
      </div>
      {issues.length > 0 && (
        <ul className="flex flex-col gap-1.5 p-4 text-meta" aria-label={t("bc.issues")}>
          {issues.map((i) => (
            <li
              key={`${i.field}-${i.key}`}
              className="flex items-start gap-1.5 text-warning-foreground"
            >
              <CircleAlert aria-hidden className="mt-0.5 size-3 shrink-0" />
              {t(i.key as MessageKey, i.vars)}
            </li>
          ))}
        </ul>
      )}
    </Panel>
  );
}

function Row({ k, children }: { k: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 justify-between gap-3">
      <span className="text-muted-foreground">{k}</span>
      <span className="min-w-0 truncate text-end tabular-nums">{children}</span>
    </div>
  );
}

const SPLIT_COLORS = [
  "bg-chart-1",
  "bg-chart-2",
  "bg-chart-3",
  "bg-chart-4",
  "bg-chart-5",
  "bg-chart-6",
];

/** Holdout, test per variant and the remainder as one stacked bar with a legend. */
export function SplitBar({
  estimate: e,
  names,
}: {
  estimate: BlockEstimate;
  names: Record<string, string>;
}) {
  const s = e.split;
  const parts = [
    ...s.variants.map((v, i) => ({
      key: v.key,
      label:
        s.mode === "test_then_winner"
          ? t("bc.split_test", { name: names[v.key] ?? v.key })
          : (names[v.key] ?? v.key),
      n: v.recipients,
      color: SPLIT_COLORS[i % SPLIT_COLORS.length],
    })),
    ...(s.mode === "test_then_winner" && s.remainder > 0
      ? [{ key: "_rem", label: t("bc.split_winner"), n: s.remainder, color: "bg-gray-500" }]
      : []),
    ...(s.holdout > 0
      ? [{ key: "_hold", label: t("bc.split_holdout"), n: s.holdout, color: "bg-gray-300" }]
      : []),
  ];
  const total = parts.reduce((a, p) => a + p.n, 0) || 1;
  return (
    <>
      <div className="flex h-2 w-full overflow-hidden rounded-full bg-muted" aria-hidden>
        {parts.map((p) => (
          <span key={p.key} className={p.color} style={{ width: `${(p.n / total) * 100}%` }} />
        ))}
      </div>
      <ul className="flex flex-col gap-0.5 text-meta">
        {parts.map((p) => (
          <li key={p.key} className="flex min-w-0 items-center justify-between gap-2 tabular-nums">
            <span className="flex min-w-0 items-center gap-1.5 text-muted-foreground">
              <span className={cn("size-2 shrink-0 rounded-[2.5px]", p.color)} />
              <span className="truncate">{p.label}</span>
            </span>
            {formatNumber(p.n)}
          </li>
        ))}
      </ul>
    </>
  );
}

// --- review and send ------------------------------------------------------------------------------------------------

export function ReviewDialog({
  broadcast: b,
  block,
  when,
  estimate,
  onClose,
}: {
  broadcast: Broadcast;
  block: Block;
  when: When;
  estimate: BlockEstimate | undefined;
  onClose: () => void;
}) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const at = !when.now && when.at ? new Date(when.at).toISOString() : undefined;
  const input = {
    env_id: env.id,
    id: b.id,
    ...(at ? { at } : {}),
    ...(rruleOf(when.repeat) ? { recurrence: rruleOf(when.repeat) } : {}),
  };
  const dry = useOpQuery<{ eta_seconds: number | null }>(
    "broadcasts.schedule",
    { ...input, dry_run: true },
    { retry: false, staleTime: 0 },
  );
  const schedule = useSave(
    "broadcasts.schedule",
    () => {
      onClose();
      navigate({
        to: "/$org/$project/$env/messaging/broadcasts/$broadcastId/runs",
        params: { org: org.slug, project: project.slug, env: env.slug, broadcastId: b.key },
      });
    },
    at ? t("mk.broadcast_scheduled") : t("bc.sending"),
  );
  const names = Object.fromEntries(
    block.variants.map((v) => [v.key, v.name || v.key.toUpperCase()]),
  );
  const reach = estimate?.first_reachable
    ? estimate.first_reachable
        .filter((r) => r.channel !== "none")
        .reduce((a, r) => a + r.recipients, 0)
    : estimate?.channels[0]?.reachable;
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="md">
        <DialogHeader>
          <DialogTitle>
            {at ? t("bc.review_schedule", { name: b.name }) : t("bc.review_send", { name: b.name })}
          </DialogTitle>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-4">
          <dl className="grid grid-cols-2 gap-3 sm:grid-cols-3">
            <Fact k={t("bc.recipients")}>{estimate ? formatNumber(estimate.audience) : "—"}</Fact>
            <Fact k={t("bc.reachable")}>{reach != null ? formatNumber(reach) : "—"}</Fact>
            <Fact k={t("bc.eta")}>
              {dry.data?.eta_seconds != null
                ? (formatMs(dry.data.eta_seconds * 1000) ?? "—")
                : estimate
                  ? (formatMs(estimate.eta_seconds * 1000) ?? "—")
                  : "—"}
            </Fact>
            <Fact k={t("bc.when")}>{at ? formatDateTime(at) : t("bc.when_now")}</Fact>
            <Fact k={t("bc.channels")}>
              {block.channels.map((c) => label("channel", c.channel)).join(", ")}
            </Fact>
            <Fact k={t("bc.ab_mode")}>{t(`bc.mode_${block.ab.mode}` as MessageKey)}</Fact>
          </dl>
          {estimate && (
            <div className="flex flex-col gap-2">
              <SplitBar estimate={estimate} names={names} />
            </div>
          )}
          {dry.isError && (
            <p className="flex items-start gap-1.5 text-meta text-destructive-foreground">
              <CircleAlert aria-hidden className="mt-0.5 size-3 shrink-0" />
              {dry.error.message}
            </p>
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          <Button
            disabled={dry.isPending || dry.isError}
            loading={schedule.isPending}
            onClick={() => schedule.mutate(input)}
          >
            <Send aria-hidden />
            {at ? t("mk.schedule_send") : t("bc.send_now")}
          </Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function Fact({ k, children }: { k: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5">
      <dt className="text-meta text-muted-foreground">{k}</dt>
      <dd className="truncate font-medium text-body tabular-nums">{children}</dd>
    </div>
  );
}

/** The broadcast's tabs: Compose and Runs. */
export function broadcastTabs(base: string, key: string, runs: number) {
  return [
    { label: t("bc.tab_compose"), href: `${base}/messaging/broadcasts/${key}`, exact: true },
    { label: t("bc.tab_runs"), href: `${base}/messaging/broadcasts/${key}/runs`, count: runs },
  ];
}

/** The two list pages' tabs: Broadcasts and Audience lists. */
export function listTabs(base: string) {
  return [
    { label: t("mk.broadcasts"), href: `${base}/messaging/broadcasts`, exact: true },
    { label: t("bc.lists"), href: `${base}/messaging/lists` },
  ];
}

/** A link to a run page. */
export function RunLink({
  broadcastKey,
  run,
  children,
}: {
  broadcastKey: string;
  run: string;
  children: ReactNode;
}) {
  const { org, project, env } = useScope();
  return (
    <Link
      to="/$org/$project/$env/messaging/broadcasts/$broadcastId/runs/$runId"
      params={{
        org: org.slug,
        project: project.slug,
        env: env.slug,
        broadcastId: broadcastKey,
        runId: run,
      }}
      className="underline-offset-2 hover:underline"
    >
      {children}
    </Link>
  );
}
