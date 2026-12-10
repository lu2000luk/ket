// Instance settings → Railway, Autoscale (27 §15, §24, #575): the rules of Ket's service (metric thresholds or
// schedule windows) with their bounds, enable switch and last decision; the rule editor; a dry run over the last
// hour (`railway_autoscale.evaluate`) that lists every minute's decision.
import { MoreHorizontal, Plus, X } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, Truncate, TwoLine } from "@/components/data-grid";
import { Ago, Section } from "@/components/settings/kit";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Switch } from "@/components/ui/switch";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import {
  DAYS,
  daysText,
  type Layout,
  layoutText,
  type Rule,
  type ScaleView,
  type Status,
  type WindowDraft,
  windowsInput,
} from "@/lib/railway";
import { regionName } from "@/lib/railway-nodes";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";

type Evaluation = Out<"railway_autoscale.evaluate">;
type Step = NonNullable<Evaluation["steps"]>[number];

const AGGS = ["avg", "min", "max", "sum", "count", "last", "p95", "increase", "rate"];
const COMBINES = ["avg", "max", "min", "sum"];
const DECISION_TONE: Record<string, Tone> = {
  scale_out: "info",
  scale_in: "info",
  schedule: "info",
  hold: "neutral",
  no_data: "warning",
  cooldown: "neutral",
  in_flight: "neutral",
  refused: "error",
  error: "error",
};
const dayNames = () => [...DAYS.map((d) => t(`rw.day.${d}` as MessageKey)), t("rw.every_day")];

function Decision({ value }: { value: string | null | undefined }) {
  if (!value) return <span className="text-muted-foreground">—</span>;
  return (
    <StatusBadge
      tone={DECISION_TONE[value] ?? "neutral"}
      label={t(`rw.decision.${value}` as MessageKey)}
    />
  );
}

function target(r: Rule): string {
  if (r.kind === "schedule") {
    const names = dayNames();
    const ws = (r.schedule?.windows ?? []).map(
      (w) => `${daysText(w.days as number[], names)} ${w.from}–${w.to} → ${w.replicas}`,
    );
    return `${ws.join("; ") || "—"} · ${r.schedule?.timezone ?? "UTC"}`;
  }
  return t("rw.metric_rule_text", {
    metric: r.metric?.metric ?? "—",
    out: String(r.scale_out_above ?? "—"),
    in: String(r.scale_in_below ?? "—"),
  });
}

export function RailwayAutoscale({ orgId }: { orgId: string; status: Status }) {
  const q = useOpQuery<Out<"railway_autoscale.list">>("railway_autoscale.list", {
    org_id: orgId,
    limit: 100,
  });
  const scale = useOpQuery<ScaleView>("railway_scale.get", { org_id: orgId });
  const [editing, setEditing] = useState<Rule | "new" | null>(null);
  const [dry, setDry] = useState<Rule | null>(null);
  const [deleting, setDeleting] = useState<Rule | null>(null);
  const update = useOpMutation("railway_autoscale.update", { onError: (e) => toast.error(e) });
  const del = useOpMutation("railway_autoscale.delete", {
    onSuccess: () => {
      toast.success(t("rw.rule_deleted"));
      setDeleting(null);
    },
    onError: (e) => toast.error(e),
  });
  const columns: Column<Rule>[] = [
    {
      id: "name",
      header: t("rw.rule_name"),
      cell: (r) => (
        <TwoLine
          primary={r.name}
          secondary={r.kind === "schedule" ? t("rw.kind_schedule") : t("rw.kind_metric")}
        />
      ),
    },
    {
      id: "enabled",
      header: t("rw.enabled"),
      className: "w-24",
      cell: (r) => (
        <Switch
          aria-label={t("rw.enable_rule", { name: r.name ?? "" })}
          checked={!!r.enabled}
          disabled={update.isPending}
          onCheckedChange={(v) => update.mutate({ org_id: orgId, name: r.name, enabled: v })}
        />
      ),
    },
    {
      id: "target",
      header: t("rw.target"),
      className: "max-w-80",
      title: target,
      cell: (r) => <Truncate>{target(r)}</Truncate>,
    },
    {
      id: "bounds",
      header: t("rw.bounds"),
      cell: (r) =>
        t("rw.bounds_text", { min: formatNumber(r.min ?? 1), max: formatNumber(r.max ?? 64) }),
    },
    {
      id: "regions",
      header: t("rw.regions"),
      defaultHidden: true,
      cell: (r) => (r.regions?.length ? r.regions.map(regionName).join(", ") : t("rw.regions_all")),
    },
    {
      id: "decision",
      header: t("rw.last_decision"),
      // below lg the rule's target and bounds keep their room
      className: "w-36 max-lg:hidden",
      cell: (r) => (
        <Decision value={(r.last_evaluation as { decision?: string } | null)?.decision} />
      ),
    },
    {
      id: "last",
      header: t("rw.last_action"),
      className: "w-32",
      defaultHidden: true,
      cell: (r) => <Ago at={r.last_action_at} />,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("rw.settings")}</span>,
      label: t("rw.settings"),
      hideable: false,
      sticky: true,
      className: "w-12",
      cell: (r) => (
        <Menu>
          <MenuTrigger
            render={
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("rw.edit_rule", { name: r.name ?? "" })}
              />
            }
          >
            <MoreHorizontal aria-hidden />
          </MenuTrigger>
          <MenuPopup align="end">
            <MenuItem onClick={() => setEditing(r)}>
              {t("rw.edit_rule", { name: r.name ?? "" })}
            </MenuItem>
            <MenuItem onClick={() => setDry(r)}>{t("rw.dry_run")}</MenuItem>
            <MenuItem variant="destructive" onClick={() => setDeleting(r)}>
              {t("rw.delete_rule", { name: r.name ?? "" })}
            </MenuItem>
          </MenuPopup>
        </Menu>
      ),
    },
  ];
  const regions = [
    ...new Set([
      ...(scale.data?.regions ?? []).map((r) => r.name ?? ""),
      ...Object.keys(scale.data?.layout ?? {}),
    ]),
  ].filter(Boolean);
  return (
    <Section
      title={t("rw.rules")}
      variant="bare"
      actions={
        <Button size="sm" onClick={() => setEditing("new")}>
          <Plus aria-hidden />
          {t("rw.new_rule")}
        </Button>
      }
    >
      <DataGrid
        id="railway-autoscale"
        label={t("rw.rules")}
        columns={columns}
        rows={q.isPending ? undefined : (q.data?.items ?? [])}
        loading={q.isPending}
        rowKey={(r) => r.name ?? ""}
        lines={2}
        onOpen={(r) => setEditing(r)}
        empty={t("rw.rules_empty")}
      />
      <Dialog open={!!editing} onOpenChange={(o) => !o && setEditing(null)}>
        <DialogPopup size="lg">
          {editing && (
            <RuleForm
              orgId={orgId}
              rule={editing === "new" ? null : editing}
              regions={regions}
              onDone={() => setEditing(null)}
            />
          )}
        </DialogPopup>
      </Dialog>
      <Dialog open={!!dry} onOpenChange={(o) => !o && setDry(null)}>
        <DialogPopup size="lg">{dry && <DryRun orgId={orgId} rule={dry} />}</DialogPopup>
      </Dialog>
      <AlertDialog open={!!deleting} onOpenChange={(o) => !o && setDeleting(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {t("rw.delete_rule", { name: deleting?.name ?? "" })}
            </AlertDialogTitle>
            <AlertDialogDescription>{t("rw.delete_rule_body")}</AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="ghost" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={del.isPending}
              onClick={() => deleting && del.mutate({ org_id: orgId, name: deleting.name })}
            >
              {t("rw.delete_rule", { name: deleting?.name ?? "" })}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </Section>
  );
}

interface Draft {
  name: string;
  kind: "metric" | "schedule";
  metric: string;
  agg: string;
  combine: string;
  out: string;
  in: string;
  for_s: string;
  min: string;
  max: string;
  step: string;
  cooldown_s: string;
  regions: string[];
  timezone: string;
  default: string;
  windows: WindowDraft[];
}

function draftOf(r: Rule | null): Draft {
  return {
    name: r?.name ?? "",
    kind: r?.kind === "schedule" ? "schedule" : "metric",
    metric: r?.metric?.metric ?? "",
    agg: r?.metric?.agg ?? "avg",
    combine: r?.metric?.combine ?? "avg",
    out: r?.scale_out_above == null ? "" : String(r.scale_out_above),
    in: r?.scale_in_below == null ? "" : String(r.scale_in_below),
    for_s: String(r?.for_s ?? 300),
    min: String(r?.min ?? 1),
    max: String(r?.max ?? 4),
    step: String(r?.step ?? 1),
    cooldown_s: String(r?.cooldown_s ?? 600),
    regions: r?.regions ?? [],
    timezone: r?.schedule?.timezone ?? Intl.DateTimeFormat().resolvedOptions().timeZone ?? "UTC",
    default: String(r?.schedule?.default ?? r?.min ?? 1),
    windows: (r?.schedule?.windows ?? []).map((w) => ({
      days: (w.days ?? []) as number[],
      from: w.from ?? "",
      to: w.to ?? "",
      replicas: w.replicas ?? 1,
    })),
  };
}

function RuleForm({
  orgId,
  rule,
  regions,
  onDone,
}: {
  orgId: string;
  rule: Rule | null;
  regions: string[];
  onDone: () => void;
}) {
  const [d, setD] = useState<Draft>(() => draftOf(rule));
  const [bad, setBad] = useState(false);
  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setD((x) => ({ ...x, [k]: v }));
  const opts = {
    onSuccess: () => {
      toast.success(t("rw.rule_saved"));
      onDone();
    },
    onError: (e: Error) => toast.error(e),
  };
  const create = useOpMutation("railway_autoscale.create", opts);
  const update = useOpMutation("railway_autoscale.update", opts);
  const days = dayNames();
  const submit = (e: FormEvent) => {
    e.preventDefault();
    const windows = d.kind === "schedule" ? windowsInput(d.windows) : [];
    if (windows === null) return setBad(true);
    setBad(false);
    const body = {
      org_id: orgId,
      name: rule?.name ?? d.name.trim(),
      kind: d.kind,
      min: Number(d.min),
      max: Number(d.max),
      cooldown_s: Number(d.cooldown_s),
      regions: d.regions,
      ...(d.kind === "metric"
        ? {
            metric: { metric: d.metric.trim(), agg: d.agg, combine: d.combine },
            scale_out_above: Number(d.out),
            scale_in_below: Number(d.in),
            for_s: Number(d.for_s),
            step: Number(d.step),
          }
        : { schedule: { timezone: d.timezone.trim(), default: Number(d.default), windows } }),
    };
    if (rule) update.mutate(body);
    else create.mutate({ ...body, enabled: true });
  };
  const num = (
    k: keyof Draft,
    label: string,
    extra: { min?: number; max?: number; step?: string } = {},
  ) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        type="number"
        size="sm"
        required
        step={extra.step ?? "1"}
        min={extra.min}
        max={extra.max}
        value={d[k] as string}
        onChange={(e) => set(k, e.currentTarget.value as never)}
      />
    </Field>
  );
  return (
    <form onSubmit={submit} className="contents">
      <DialogHeader>
        <DialogTitle>
          {rule ? t("rw.edit_rule", { name: rule.name ?? "" }) : t("rw.new_rule")}
        </DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("rw.rule_name")}</FieldLabel>
            <Input
              size="sm"
              required
              disabled={!!rule}
              pattern="[a-z0-9][a-z0-9_-]*"
              maxLength={64}
              value={d.name}
              onChange={(e) => set("name", e.currentTarget.value)}
            />
          </Field>
          <Field>
            <FieldLabel>{t("rw.kind")}</FieldLabel>
            <Choice
              size="sm"
              className="w-full"
              label={t("rw.kind")}
              value={d.kind}
              options={[
                { value: "metric", label: t("rw.kind_metric") },
                { value: "schedule", label: t("rw.kind_schedule") },
              ]}
              onChange={(v) => set("kind", v as Draft["kind"])}
            />
          </Field>
        </div>
        {d.kind === "metric" ? (
          <>
            <div className="grid gap-4 sm:grid-cols-3">
              <Field className="sm:col-span-1">
                <FieldLabel>{t("rw.metric")}</FieldLabel>
                <Input
                  size="sm"
                  required
                  className="font-mono"
                  placeholder="railway.cpu_usage"
                  value={d.metric}
                  onChange={(e) => set("metric", e.currentTarget.value)}
                />
              </Field>
              <Field>
                <FieldLabel>{t("rw.agg")}</FieldLabel>
                <Choice
                  size="sm"
                  className="w-full"
                  label={t("rw.agg")}
                  value={d.agg}
                  options={AGGS.map((x) => ({ value: x, label: x }))}
                  onChange={(v) => set("agg", v)}
                />
              </Field>
              <Field>
                <FieldLabel>{t("rw.combine")}</FieldLabel>
                <Choice
                  size="sm"
                  className="w-full"
                  label={t("rw.combine")}
                  value={d.combine}
                  options={COMBINES.map((x) => ({ value: x, label: x }))}
                  onChange={(v) => set("combine", v)}
                />
              </Field>
            </div>
            <div className="grid gap-4 sm:grid-cols-4">
              {num("out", t("rw.out_above"), { step: "any" })}
              {num("in", t("rw.in_below"), { step: "any" })}
              {num("for_s", t("rw.for_s"), { min: 60 })}
              {num("step", t("rw.step"), { min: 1, max: 16 })}
            </div>
          </>
        ) : (
          <>
            <div className="grid gap-4 sm:grid-cols-2">
              <Field>
                <FieldLabel>{t("rw.timezone")}</FieldLabel>
                <Input
                  size="sm"
                  required
                  value={d.timezone}
                  onChange={(e) => set("timezone", e.currentTarget.value)}
                />
              </Field>
              {num("default", t("rw.default_replicas"), { min: 1, max: 64 })}
            </div>
            <fieldset className="flex flex-col gap-2">
              <legend className="mb-2 font-medium text-sm">{t("rw.windows")}</legend>
              {d.windows.map((w, i) => (
                <div
                  // biome-ignore lint/suspicious/noArrayIndexKey: windows have no id; rows only append or remove
                  key={i}
                  className="grid grid-cols-[minmax(0,1fr)_auto] items-end gap-2 sm:grid-cols-[minmax(0,2fr)_6rem_6rem_5rem_auto]"
                >
                  <Picker
                    multiple
                    size="sm"
                    className="col-span-2 sm:col-span-1"
                    label={t("rw.window_days")}
                    placeholder={days[7]}
                    options={DAYS.map((x) => ({ value: String(x), label: days[x - 1] }))}
                    value={w.days.map(String)}
                    onChange={(xs) =>
                      set(
                        "windows",
                        d.windows.map((y, j) => (j === i ? { ...y, days: xs.map(Number) } : y)),
                      )
                    }
                  />
                  <Input
                    size="sm"
                    type="time"
                    aria-label={t("rw.window_from")}
                    value={w.from}
                    onChange={(e) =>
                      set(
                        "windows",
                        d.windows.map((y, j) =>
                          j === i ? { ...y, from: e.currentTarget.value } : y,
                        ),
                      )
                    }
                  />
                  <Input
                    size="sm"
                    type="time"
                    aria-label={t("rw.window_to")}
                    value={w.to}
                    onChange={(e) =>
                      set(
                        "windows",
                        d.windows.map((y, j) =>
                          j === i ? { ...y, to: e.currentTarget.value } : y,
                        ),
                      )
                    }
                  />
                  <Input
                    size="sm"
                    type="number"
                    min={1}
                    max={64}
                    aria-label={t("rw.replicas")}
                    value={String(w.replicas)}
                    onChange={(e) =>
                      set(
                        "windows",
                        d.windows.map((y, j) =>
                          j === i ? { ...y, replicas: Number(e.currentTarget.value) } : y,
                        ),
                      )
                    }
                  />
                  <Button
                    type="button"
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("rw.remove_window")}
                    onClick={() =>
                      set(
                        "windows",
                        d.windows.filter((_, j) => j !== i),
                      )
                    }
                  >
                    <X aria-hidden />
                  </Button>
                </div>
              ))}
              <div>
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  onClick={() =>
                    set("windows", [
                      ...d.windows,
                      { days: [1, 2, 3, 4, 5], from: "08:00", to: "20:00", replicas: 2 },
                    ])
                  }
                >
                  <Plus aria-hidden />
                  {t("rw.add_window")}
                </Button>
              </div>
              {bad && <p className="text-destructive text-sm">{t("rw.window_bad")}</p>}
            </fieldset>
          </>
        )}
        <div className="grid gap-4 sm:grid-cols-3">
          {num("min", t("rw.min"), { min: 1, max: 64 })}
          {num("max", t("rw.max"), { min: 1, max: 64 })}
          {num("cooldown_s", t("rw.cooldown_s"), { min: 300 })}
        </div>
        <Field>
          <FieldLabel>{t("rw.regions")}</FieldLabel>
          <Picker
            multiple
            size="sm"
            label={t("rw.regions")}
            placeholder={t("rw.regions_all")}
            options={regions.map((r) => ({ value: r, label: regionName(r) }))}
            value={d.regions}
            onChange={(xs) => set("regions", xs)}
          />
        </Field>
      </DialogPanel>
      <DialogFooter>
        <Button type="submit" loading={create.isPending || update.isPending}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}

function DryRun({ orgId, rule }: { orgId: string; rule: Rule }) {
  const q = useOpQuery<Evaluation>(
    "railway_autoscale.evaluate",
    { org_id: orgId, name: rule.name },
    { staleTime: 0 },
  );
  const columns: Column<Step>[] = [
    { id: "at", header: t("rw.at"), className: "w-32", cell: (s) => <Ago at={s.at} /> },
    {
      id: "value",
      header: t("rw.value"),
      numeric: true,
      cell: (s) => (s.value == null ? "—" : formatNumber(s.value)),
    },
    {
      id: "decision",
      header: t("rw.decision"),
      className: "w-36",
      cell: (s) => <Decision value={s.decision} />,
    },
    { id: "layout", header: t("rw.layout"), cell: (s) => layoutText(s.layout as Layout) },
  ];
  const acted = (q.data?.steps ?? []).filter((s) => s.acted || s.decision !== "hold");
  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("rw.dry_run_title", { name: rule.name ?? "" })}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-4">
        {q.isError ? (
          <Alert variant="error">
            <AlertDescription>{q.error.message}</AlertDescription>
          </Alert>
        ) : (
          <>
            {q.data && (
              <div className="flex flex-wrap gap-x-6 gap-y-1 text-sm">
                <span>{t("rw.actions_n", { n: formatNumber(q.data.actions ?? 0) })}</span>
                <span className="text-muted-foreground">
                  {t("rw.final_layout")} {layoutText(q.data.final as Layout)}
                </span>
              </div>
            )}
            <DataGrid
              label={t("rw.dry_run")}
              columns={columns}
              rows={q.isPending ? undefined : acted}
              loading={q.isPending}
              rowKey={(s) => s.at ?? ""}
              controls={false}
              maxHeight="24rem"
              empty={t("rw.decision.hold")}
            />
          </>
        )}
      </DialogPanel>
    </>
  );
}
