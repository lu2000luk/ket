// The create / edit sheet of a scheduled report (02 §10.9, DESIGN.md forms: one column, labels above, one-line hints,
// "(optional)", validate on submit with specific messages, a save bar). Schedules are presets that map to cron, or a
// raw cron; deliveries are a list of email, Slack and webhook destinations.

import { Mail, MessageSquare, Plus, Trash2, Webhook } from "lucide-react";
import { type FormEvent, type ReactNode, useEffect, useId, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { EntityIcon, WithIcon } from "@/components/icons/entity-icon";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Dashboard } from "@/lib/dashboards";
import { type MessageKey, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import {
  type Delivery,
  type Frequency,
  fromCron,
  type Report,
  type ReportParams,
  type ScheduleForm,
  toCron,
  weekdayLabel,
} from "@/lib/reports";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

interface DraftDelivery {
  kind: Delivery["kind"];
  to: string;
  secret: string;
  channel: string;
  whk: string;
}

interface Draft {
  name: string;
  description: string;
  sourceKind: "dashboard" | "insights";
  dashboard: string;
  insights: string[];
  schedule: ScheduleForm;
  timezone: string;
  covers: string;
  deliveries: DraftDelivery[];
  narrative: boolean;
  charts: boolean;
  xlsx: boolean;
  csv: boolean;
  enabled: boolean;
}

const COVERS = [
  "",
  "window:day",
  "window:week",
  "window:month",
  "range:24h",
  "range:7d",
  "range:30d",
  "range:90d",
] as const;
const coversLabel = (v: string): string => {
  if (!v) return t("reports.range_dashboard");
  const [k, x] = v.split(":");
  return t(`reports.${k}_${x}` as MessageKey);
};
const FREQS: Frequency[] = ["daily", "weekdays", "weekly", "monthly", "custom"];

const blank = (kind: Delivery["kind"]): DraftDelivery => ({
  kind,
  to: "",
  secret: "",
  channel: "",
  whk: "",
});

function draftOf(r: Report | null, defaultDashboard?: string): Draft {
  if (!r)
    return {
      name: "",
      description: "",
      sourceKind: "dashboard",
      dashboard: defaultDashboard ?? "",
      insights: [],
      schedule: { freq: "weekly", day: 1, time: "08:00", cron: "0 8 * * 1" },
      timezone: "",
      covers: "window:week",
      deliveries: [blank("email")],
      narrative: false,
      charts: true,
      xlsx: false,
      csv: false,
      enabled: true,
    };
  const p = r.params ?? {};
  return {
    name: r.name,
    description: r.description ?? "",
    sourceKind: "dashboard" in r.source ? "dashboard" : "insights",
    dashboard: "dashboard" in r.source ? r.source.dashboard : "",
    insights: "insights" in r.source ? r.source.insights : [],
    schedule: fromCron(r.schedule.cron),
    timezone: r.schedule.timezone ?? "",
    covers: p.window ? `window:${p.window}` : p.range ? `range:${p.range}` : "",
    deliveries: r.delivery.map((d) => ({
      kind: d.kind,
      to: (d.to ?? []).join(", "),
      secret: d.secret ?? d.url_secret ?? "",
      channel: d.channel ?? "",
      whk: d.whk ?? "",
    })),
    narrative: r.narrative,
    charts: r.attachments?.inline_charts ?? true,
    xlsx: r.attachments?.xlsx ?? false,
    csv: r.attachments?.csv ?? false,
    enabled: r.enabled,
  };
}

function deliveryOf(d: DraftDelivery): Delivery | null {
  if (d.kind === "email") {
    const to = d.to
      .split(/[,\s]+/)
      .map((s) => s.trim())
      .filter(Boolean);
    return to.length ? { kind: "email", to } : null;
  }
  if (d.kind === "slack")
    return d.secret.trim()
      ? {
          kind: "slack",
          secret: d.secret.trim(),
          ...(d.channel.trim() ? { channel: d.channel.trim() } : {}),
        }
      : null;
  if (d.whk.trim()) return { kind: "webhook", whk: d.whk.trim() };
  return d.secret.trim() ? { kind: "webhook", url_secret: d.secret.trim() } : null;
}

function paramsOf(draft: Draft, base: ReportParams | undefined): ReportParams {
  const { range: _r, window: _w, ...rest } = base ?? {};
  if (!draft.covers) return rest;
  const [k, v] = draft.covers.split(":");
  return { ...rest, [k]: v } as ReportParams;
}

export function ReportEditor({
  open,
  report,
  envId,
  projectId,
  projectTz,
  defaultDashboard,
  onClose,
  onSaved,
}: {
  open: boolean;
  /** null: create */
  report: Report | null;
  envId: string;
  projectId: string;
  projectTz: string;
  defaultDashboard?: string;
  onClose: () => void;
  onSaved?: (r: Report) => void;
}) {
  const [draft, setDraft] = useState<Draft>(() => draftOf(report, defaultDashboard));
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [failure, setFailure] = useState<unknown>(null);
  // biome-ignore lint/correctness/useExhaustiveDependencies: reset only when the sheet opens
  useEffect(() => {
    if (open) {
      setDraft(draftOf(report, defaultDashboard));
      setErrors({});
      setFailure(null);
    }
  }, [open]);
  const dashboards = useOpQuery<{ dashboards: Dashboard[] }>(
    "dashboards.list",
    { project_id: projectId, limit: 200 },
    { enabled: open },
  );
  const insights = useOpQuery<{ insights: SavedInsight[] }>(
    "insights.list",
    { project_id: projectId },
    { enabled: open },
  );
  const create = useOpMutation<Report>("reports.create");
  const update = useOpMutation<Report>("reports.update");
  const busy = create.isPending || update.isPending;
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setDraft((d) => ({ ...d, [k]: v }));
  const setDelivery = (i: number, patch: Partial<DraftDelivery>) =>
    setDraft((d) => ({
      ...d,
      deliveries: d.deliveries.map((x, j) => (j === i ? { ...x, ...patch } : x)),
    }));

  async function submit(e: FormEvent) {
    e.preventDefault();
    const errs: Record<string, string> = {};
    if (!draft.name.trim()) errs.name = t("reports.f_name_required");
    if (draft.sourceKind === "dashboard" ? !draft.dashboard : draft.insights.length === 0)
      errs.source = t("reports.f_source_required");
    if (draft.schedule.freq === "custom" && !draft.schedule.cron.trim())
      errs.cron = t("reports.f_cron_required");
    setErrors(errs);
    if (Object.keys(errs).length) return;
    const body = {
      env_id: envId,
      name: draft.name.trim(),
      ...(draft.description.trim() || report
        ? { description: draft.description.trim() || null }
        : {}),
      source:
        draft.sourceKind === "dashboard"
          ? { dashboard: draft.dashboard }
          : { insights: draft.insights },
      schedule: {
        cron: toCron(draft.schedule),
        ...(draft.timezone.trim() ? { timezone: draft.timezone.trim() } : {}),
      },
      params: paramsOf(draft, report?.params),
      delivery: draft.deliveries.map(deliveryOf).filter((d): d is Delivery => d !== null),
      narrative: draft.narrative,
      attachments: { inline_charts: draft.charts, xlsx: draft.xlsx, csv: draft.csv },
      enabled: draft.enabled,
    };
    try {
      const saved = report
        ? await update.mutateAsync({ ...body, id: report.id })
        : await create.mutateAsync(body);
      toast.success(report ? t("reports.saved") : t("reports.created"));
      onSaved?.(saved);
      onClose();
    } catch (err) {
      setFailure(err);
    }
  }

  const ins = insights.data?.insights ?? [];
  const dashboardItems = (dashboards.data?.dashboards ?? []).map((d) => ({
    value: d.id,
    label: d.name,
    icon: <EntityIcon icon={d.icon} kind="dashboard" />,
  }));
  return (
    <Sheet open={open} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:36rem]">
        <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col" noValidate>
          <SheetHeader>
            <SheetTitle>{report ? t("reports.editor_edit") : t("reports.editor_new")}</SheetTitle>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            {!!failure && (
              <Alert variant="error">
                <AlertDescription>
                  <ErrorFix error={failure} className="text-sm" />
                </AlertDescription>
              </Alert>
            )}
            <Group>
              <Row label={t("reports.f_name")} error={errors.name}>
                {(id) => (
                  <Input
                    id={id}
                    value={draft.name}
                    maxLength={200}
                    aria-invalid={!!errors.name || undefined}
                    onChange={(e) => set("name", e.target.value)}
                    placeholder="Weekly growth"
                  />
                )}
              </Row>
              <Row label={t("reports.f_description")} optional>
                {(id) => (
                  <Textarea
                    id={id}
                    rows={2}
                    maxLength={1000}
                    value={draft.description}
                    onChange={(e) => set("description", e.target.value)}
                  />
                )}
              </Row>
            </Group>

            <Group title={t("reports.f_source")}>
              <SegmentedControl size="sm" aria-label={t("reports.f_source")}>
                {(["dashboard", "insights"] as const).map((k) => (
                  <SegmentedControlItem
                    key={k}
                    aria-current={draft.sourceKind === k ? "page" : undefined}
                    onClick={() => set("sourceKind", k)}
                  >
                    {k === "dashboard" ? t("reports.f_dashboard") : t("reports.f_insights")}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
              {draft.sourceKind === "dashboard" ? (
                <Row label={t("reports.f_dashboard")} error={errors.source}>
                  {(id) => (
                    <Select
                      items={dashboardItems}
                      value={draft.dashboard || null}
                      onValueChange={(v) => set("dashboard", String(v ?? ""))}
                    >
                      <SelectTrigger id={id} aria-invalid={!!errors.source || undefined}>
                        <SelectIconValue
                          items={dashboardItems}
                          placeholder={t("reports.f_dashboard_pick")}
                        />
                      </SelectTrigger>
                      <SelectPopup>
                        {dashboardItems.map((d) => (
                          <SelectItem key={d.value} value={d.value} icon={d.icon}>
                            {d.label}
                          </SelectItem>
                        ))}
                      </SelectPopup>
                    </Select>
                  )}
                </Row>
              ) : (
                <Row
                  label={t("reports.f_insights")}
                  hint={t("reports.f_insights_hint")}
                  error={errors.source}
                >
                  {() => (
                    <div className="flex max-h-56 w-full flex-col overflow-auto rounded-lg border">
                      {ins.map((i) => {
                        const on = draft.insights.includes(i.id);
                        return (
                          // biome-ignore lint/a11y/noLabelWithoutControl: the checkbox is inside
                          <label
                            key={i.id}
                            className="flex min-h-9 cursor-pointer items-center gap-2 border-b px-3 text-body last:border-b-0 hover:bg-accent"
                          >
                            <Checkbox
                              checked={on}
                              disabled={!on && draft.insights.length >= 24}
                              onCheckedChange={(c) =>
                                set(
                                  "insights",
                                  c
                                    ? [...draft.insights, i.id]
                                    : draft.insights.filter((x) => x !== i.id),
                                )
                              }
                            />
                            <WithIcon icon={i.icon} kind="insight">
                              {i.name}
                            </WithIcon>
                          </label>
                        );
                      })}
                    </div>
                  )}
                </Row>
              )}
            </Group>

            <Group title={t("reports.schedule")}>
              <div className="grid grid-cols-2 gap-3 sm:grid-cols-3">
                <Row label={t("reports.f_frequency")}>
                  {(id) => (
                    <Select
                      items={FREQS.map((f) => ({
                        value: f,
                        label: t(`reports.freq_${f}` as MessageKey),
                      }))}
                      value={draft.schedule.freq}
                      onValueChange={(v) =>
                        set("schedule", {
                          ...draft.schedule,
                          freq: v as Frequency,
                          cron: v === "custom" ? toCron(draft.schedule) : draft.schedule.cron,
                        })
                      }
                    >
                      <SelectTrigger id={id}>
                        <SelectValue />
                      </SelectTrigger>
                      <SelectPopup>
                        {FREQS.map((f) => (
                          <SelectItem key={f} value={f}>
                            {t(`reports.freq_${f}` as MessageKey)}
                          </SelectItem>
                        ))}
                      </SelectPopup>
                    </Select>
                  )}
                </Row>
                {draft.schedule.freq === "weekly" && (
                  <Row label={t("reports.f_day")}>
                    {(id) => (
                      <Select
                        items={[1, 2, 3, 4, 5, 6, 7].map((d) => ({
                          value: d,
                          label: weekdayLabel(d),
                        }))}
                        value={draft.schedule.day}
                        onValueChange={(v) =>
                          set("schedule", { ...draft.schedule, day: Number(v) })
                        }
                      >
                        <SelectTrigger id={id}>
                          <SelectValue />
                        </SelectTrigger>
                        <SelectPopup>
                          {[1, 2, 3, 4, 5, 6, 7].map((d) => (
                            <SelectItem key={d} value={d}>
                              {weekdayLabel(d)}
                            </SelectItem>
                          ))}
                        </SelectPopup>
                      </Select>
                    )}
                  </Row>
                )}
                {draft.schedule.freq === "monthly" && (
                  <Row label={t("reports.f_dom")}>
                    {(id) => (
                      <Input
                        id={id}
                        type="number"
                        min={1}
                        max={28}
                        value={draft.schedule.day}
                        onChange={(e) =>
                          set("schedule", {
                            ...draft.schedule,
                            day: Math.min(28, Math.max(1, Number(e.target.value) || 1)),
                          })
                        }
                      />
                    )}
                  </Row>
                )}
                {draft.schedule.freq !== "custom" && (
                  <Row label={t("reports.f_time")}>
                    {(id) => (
                      <Input
                        id={id}
                        type="time"
                        value={draft.schedule.time}
                        onChange={(e) =>
                          set("schedule", { ...draft.schedule, time: e.target.value || "08:00" })
                        }
                      />
                    )}
                  </Row>
                )}
              </div>
              {draft.schedule.freq === "custom" && (
                <Row
                  label={t("reports.f_cron")}
                  hint={t("reports.f_cron_hint")}
                  error={errors.cron}
                >
                  {(id) => (
                    <Input
                      id={id}
                      className="font-mono"
                      value={draft.schedule.cron}
                      aria-invalid={!!errors.cron || undefined}
                      onChange={(e) => set("schedule", { ...draft.schedule, cron: e.target.value })}
                      placeholder="0 8 * * 1"
                    />
                  )}
                </Row>
              )}
              <Row
                label={t("reports.f_timezone")}
                optional
                hint={t("reports.f_timezone_hint", { tz: projectTz })}
              >
                {(id) => (
                  <Input
                    id={id}
                    value={draft.timezone}
                    onChange={(e) => set("timezone", e.target.value)}
                    placeholder={projectTz}
                  />
                )}
              </Row>
              <Row label={t("reports.f_covers")} hint={t("reports.f_covers_hint")}>
                {(id) => (
                  <Select
                    items={COVERS.map((c) => ({ value: c, label: coversLabel(c) }))}
                    value={draft.covers}
                    onValueChange={(v) => set("covers", String(v ?? ""))}
                  >
                    <SelectTrigger id={id}>
                      <SelectValue />
                    </SelectTrigger>
                    <SelectPopup>
                      {COVERS.map((c) => (
                        <SelectItem key={c || "dashboard"} value={c}>
                          {coversLabel(c)}
                        </SelectItem>
                      ))}
                    </SelectPopup>
                  </Select>
                )}
              </Row>
            </Group>

            <Group title={t("reports.f_delivery")} description={t("reports.f_delivery_hint")}>
              {draft.deliveries.map((d, i) => (
                <DeliveryRow
                  // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional while editing
                  key={i}
                  d={d}
                  onChange={(patch) => setDelivery(i, patch)}
                  onRemove={() =>
                    set(
                      "deliveries",
                      draft.deliveries.filter((_, j) => j !== i),
                    )
                  }
                />
              ))}
              <Menu>
                <MenuTrigger
                  render={
                    <Button type="button" variant="outline" size="sm" className="self-start" />
                  }
                >
                  <Plus aria-hidden />
                  {t("reports.f_add_delivery")}
                </MenuTrigger>
                <MenuPopup align="start">
                  {(["email", "slack", "webhook"] as const).map((k) => (
                    <MenuItem
                      key={k}
                      onClick={() => set("deliveries", [...draft.deliveries, blank(k)])}
                    >
                      {KIND_ICON[k]}
                      {t(`reports.kind_${k}` as MessageKey)}
                    </MenuItem>
                  ))}
                </MenuPopup>
              </Menu>
            </Group>

            <Group title={t("reports.f_attachments")}>
              <Toggle
                label={t("reports.f_inline_charts")}
                hint={t("reports.f_inline_charts_hint")}
                checked={draft.charts}
                onChange={(v) => set("charts", v)}
              />
              <Toggle
                label={t("reports.f_xlsx")}
                hint={t("reports.f_xlsx_hint")}
                checked={draft.xlsx}
                onChange={(v) => set("xlsx", v)}
              />
              <Toggle
                label={t("reports.f_csv")}
                hint={t("reports.f_csv_hint")}
                checked={draft.csv}
                onChange={(v) => set("csv", v)}
              />
            </Group>

            <Group>
              <Toggle
                label={t("reports.f_narrative")}
                hint={t("reports.f_narrative_hint")}
                checked={draft.narrative}
                onChange={(v) => set("narrative", v)}
              />
              <Toggle
                label={t("reports.f_enabled")}
                hint={t("reports.f_enabled_hint")}
                checked={draft.enabled}
                onChange={(v) => set("enabled", v)}
              />
            </Group>
          </SheetBody>
          <SheetFooter>
            <Button type="button" variant="ghost" onClick={onClose}>
              {t("reports.f_cancel")}
            </Button>
            <Button type="submit" loading={busy}>
              {report ? t("reports.f_save") : t("reports.f_create")}
            </Button>
          </SheetFooter>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

export const KIND_ICON: Record<Delivery["kind"], ReactNode> = {
  email: <Mail aria-hidden />,
  slack: <MessageSquare aria-hidden />,
  webhook: <Webhook aria-hidden />,
};

function DeliveryRow({
  d,
  onChange,
  onRemove,
}: {
  d: DraftDelivery;
  onChange: (patch: Partial<DraftDelivery>) => void;
  onRemove: () => void;
}) {
  return (
    <div className="flex flex-col gap-3 rounded-xl border p-3">
      <div className="flex items-center gap-2">
        <span className="flex items-center gap-1.5 font-medium text-body [&_svg]:size-4 [&_svg]:text-muted-foreground">
          {KIND_ICON[d.kind]}
          {t(`reports.kind_${d.kind}` as MessageKey)}
        </span>
        <Button
          type="button"
          variant="ghost"
          size="icon-sm"
          className="ms-auto"
          aria-label={t("reports.f_remove")}
          onClick={onRemove}
        >
          <Trash2 aria-hidden />
        </Button>
      </div>
      {d.kind === "email" && (
        <Row label={t("reports.f_to")} hint={t("reports.f_to_hint")}>
          {(id) => (
            <Input
              id={id}
              value={d.to}
              onChange={(e) => onChange({ to: e.target.value })}
              placeholder="team@example.com"
            />
          )}
        </Row>
      )}
      {d.kind === "slack" && (
        <div className="grid grid-cols-2 gap-3">
          <Row label={t("reports.f_secret")}>
            {(id) => (
              <Input
                id={id}
                className="font-mono"
                value={d.secret}
                onChange={(e) => onChange({ secret: e.target.value })}
                placeholder="opsSlack"
              />
            )}
          </Row>
          <Row label={t("reports.f_channel")} optional>
            {(id) => (
              <Input
                id={id}
                value={d.channel}
                onChange={(e) => onChange({ channel: e.target.value })}
                placeholder="C0123456"
              />
            )}
          </Row>
          <p className="col-span-2 text-meta text-muted-foreground">{t("reports.f_secret_hint")}</p>
        </div>
      )}
      {d.kind === "webhook" && (
        <Row label={t("reports.f_whk")} hint={t("reports.f_whk_hint")}>
          {(id) => (
            <Input
              id={id}
              className="font-mono"
              value={d.whk}
              onChange={(e) => onChange({ whk: e.target.value })}
              placeholder="whk_…"
            />
          )}
        </Row>
      )}
    </div>
  );
}

function Group({
  title,
  description,
  children,
}: {
  title?: string;
  description?: string;
  children: ReactNode;
}) {
  return (
    <fieldset className="flex min-w-0 flex-col gap-3">
      {title && (
        <legend className="mb-3 flex flex-col gap-0.5">
          <span className="text-section">{title}</span>
          {description && <span className="text-meta text-muted-foreground">{description}</span>}
        </legend>
      )}
      {children}
    </fieldset>
  );
}

function Row({
  label,
  hint,
  error,
  optional,
  children,
}: {
  label: string;
  hint?: string;
  error?: string;
  optional?: boolean;
  children: (id: string) => ReactNode;
}) {
  const id = useId();
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <label htmlFor={id} className="font-medium text-body">
        {label}
        {optional && (
          <span className="ms-1 font-normal text-muted-foreground">{t("reports.f_optional")}</span>
        )}
      </label>
      {children(id)}
      {error ? (
        <p className="text-destructive-foreground text-meta" role="alert">
          {error}
        </p>
      ) : (
        hint && <p className="text-meta text-muted-foreground">{hint}</p>
      )}
    </div>
  );
}

function Toggle({
  label,
  hint,
  checked,
  onChange,
}: {
  label: string;
  hint: string;
  checked: boolean;
  onChange: (v: boolean) => void;
}) {
  const id = useId();
  return (
    <div className={cn("flex items-start justify-between gap-4")}>
      <div className="flex min-w-0 flex-col gap-0.5">
        <label htmlFor={id} className="font-medium text-body">
          {label}
        </label>
        <p className="text-meta text-muted-foreground">{hint}</p>
      </div>
      <Switch id={id} checked={checked} onCheckedChange={(v) => onChange(!!v)} />
    </div>
  );
}
