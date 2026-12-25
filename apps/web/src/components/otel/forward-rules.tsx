// The forward rules of one destination (21 §5.2, §16): an ordered list (first match wins) with drag handles and
// arrow keys, each rule's 24 h sparkline and enable switch, and an editor that runs the draft on real items while it
// is written: what is sent, what the rule changed, which step kept an item back (`forward_rules.preview`). Before and
// after sit in one row and dropped items stay listed, as in Cribl's Data Preview and Datadog's Pipeline Simulation.
import { useQueryClient } from "@tanstack/react-query";
import { ArrowRight, Copy, GripVertical, Pencil, Plus, Route, Send, Trash2, X } from "lucide-react";
import { type FormEvent, useMemo, useState } from "react";
import { fmtCompact } from "@/components/charts/format";
import { Sparkline } from "@/components/charts/sparkline";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { type KexError, KexField, kexError } from "@/components/kex-field";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Ago, Section } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { ToggleChips } from "@/components/toggle-chips";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Sheet,
  SheetBody,
  SheetClose,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Slider } from "@/components/ui/slider";
import { Switch } from "@/components/ui/switch";
import { useReorder } from "@/components/widgets/reorder";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

type Signal = "traces" | "logs" | "metrics" | "events" | "alerts";
type PiiMode = "env_policy" | "raw" | "env_policy_plus";
type PiiKey = { key: string; action: "mask" | "hash" | "drop" };
type AttrOp = {
  op: "drop" | "keep_only" | "rename" | "set";
  on?: "attributes" | "resource";
  keys?: string[];
  from?: string;
  to?: string;
  key?: string;
  value?: unknown;
};

export interface ForwardRule {
  id: string;
  position: number;
  name: string;
  enabled: boolean;
  signals: Signal[];
  filter: string | null;
  sample_pct: number;
  keep_errors: boolean;
  include_pulled: boolean;
  pii: { mode: PiiMode; keys?: PiiKey[] };
  attributes: AttrOp[];
  batch: {
    max_items?: number;
    max_bytes?: number;
    max_delay_ms?: number;
    compression?: string | null;
  };
  destination: { id: string; name: string | null; kind: string | null; status: string };
  last_error: string | null;
  last_error_at: string | null;
}

type Stats = {
  matched: number;
  sampled_out: number;
  sent: number;
  dropped: number;
  points: { at: string; sent: number; dropped: number }[];
};

type PreviewItem = {
  signal: Signal;
  service: string;
  name: string;
  time: string;
  rule: string | null;
  dropped_by: "signal" | "filter" | "sample" | null;
  before: Record<string, unknown>;
  after: Record<string, unknown> | null;
  merged_into: number | null;
};

type Preview = {
  items: PreviewItem[];
  matched: number;
  sampled_out: number;
  sent: number;
  unmatched: number;
  estimate:
    | { signal: string; received_per_s: number; items_per_s: number; bytes_per_s: number }[]
    | null;
};

/** what a rule's filter may read (`Ket.Otel.Forward.Rule` vars) */
export const RULE_VARIABLES: Record<string, string> = {
  signal: "string",
  service: "string",
  name: "string",
  kind: "string",
  status: "string",
  duration_ms: "number",
  severity: "number",
  severity_text: "string",
  body: "string",
  trace_id: "string",
  sampled: "bool",
  source: "string",
  user: "string",
  "resource.": "any",
  "attrs.": "any",
  "metric.kind": "string",
  "metric.unit": "string",
};

/** one attribute operation as its row edits it: every field is text */
interface OpRow {
  id: number;
  op: AttrOp["op"];
  on: "attributes" | "resource";
  a: string;
  b: string;
}

export interface RuleDraft {
  name: string;
  signals: string[];
  filter: string;
  sample: number;
  keepErrors: boolean;
  includePulled: boolean;
  pii: PiiMode;
  piiKeys: (PiiKey & { id: number })[];
  ops: OpRow[];
  maxItems: string;
  maxBytes: string;
  maxDelay: string;
  compression: "" | "gzip" | "none";
}

let row = 0;
const nextRow = () => ++row;

const TELEMETRY = ["traces", "logs", "metrics"];

export const emptyRule = (signals: string[] = TELEMETRY): RuleDraft => ({
  name: "",
  signals,
  filter: "",
  sample: 100,
  keepErrors: true,
  includePulled: false,
  pii: "env_policy",
  piiKeys: [],
  ops: [],
  maxItems: "",
  maxBytes: "",
  maxDelay: "",
  compression: "",
});

const text = (v: unknown) => (typeof v === "string" ? v : v === undefined ? "" : JSON.stringify(v));

export const draftOfRule = (r: ForwardRule): RuleDraft => ({
  name: r.name,
  signals: r.signals,
  filter: r.filter ?? "",
  sample: r.sample_pct,
  keepErrors: r.keep_errors,
  includePulled: r.include_pulled,
  pii: r.pii.mode ?? "env_policy",
  piiKeys: (r.pii.keys ?? []).map((k) => ({ ...k, id: nextRow() })),
  ops: r.attributes.map((o) => ({
    id: nextRow(),
    op: o.op,
    on: o.on ?? "attributes",
    a: o.keys?.join(", ") ?? o.from ?? o.key ?? "",
    b: o.to ?? text(o.value),
  })),
  maxItems: text(r.batch.max_items),
  maxBytes: text(r.batch.max_bytes),
  maxDelay: text(r.batch.max_delay_ms),
  compression: (r.batch.compression as "gzip" | "none" | null) ?? "",
});

const list = (s: string) =>
  s
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);

/** `42`, `true` and quoted text as JSON, anything else as the text typed */
function literal(s: string): unknown {
  try {
    const v = JSON.parse(s);
    return v !== null && typeof v === "object" ? s : v;
  } catch {
    return s;
  }
}

const WHOLE = ["metrics", "alerts"];
/** metrics and incidents are never sampled: a rule with one keeps everything */
const sampled = (signals: string[]) => !signals.some((s) => WHOLE.includes(s));

/** The Op's fields of a draft; half-filled rows are left out, so a preview can run while one is typed. */
export function ruleInput(d: RuleDraft) {
  const batch = {
    ...(d.maxItems ? { max_items: Number(d.maxItems) } : {}),
    ...(d.maxBytes ? { max_bytes: Number(d.maxBytes) } : {}),
    ...(d.maxDelay ? { max_delay_ms: Number(d.maxDelay) } : {}),
    ...(d.compression ? { compression: d.compression } : {}),
  };
  return {
    signals: d.signals,
    filter: d.filter.trim() || null,
    sample_pct: sampled(d.signals) ? d.sample : 100,
    keep_errors: d.keepErrors,
    include_pulled: d.includePulled,
    pii: {
      mode: d.pii,
      keys:
        d.pii === "env_policy_plus"
          ? d.piiKeys
              .filter((k) => k.key.trim())
              .map((k) => ({ key: k.key.trim(), action: k.action }))
          : [],
    },
    attributes: d.ops.flatMap((o): AttrOp[] => {
      const a = o.a.trim();
      if (!a) return [];
      if (o.op === "drop" || o.op === "keep_only") return [{ op: o.op, on: o.on, keys: list(a) }];
      if (o.op === "rename")
        return o.b.trim() ? [{ op: "rename", on: o.on, from: a, to: o.b.trim() }] : [];
      return [{ op: "set", on: o.on, key: a, value: literal(o.b) }];
    }),
    batch,
  };
}

const withoutNull = <T extends object>(o: T) =>
  Object.fromEntries(Object.entries(o).filter(([, v]) => v !== null));

const signalLabel = (s: string) => t(`fwd.signal.${s}` as MessageKey);

/** A rule in a few words: "Traces, Logs · 10% + errors · PII raw". */
export function ruleSummary(r: ForwardRule): string {
  return [
    r.signals.map(signalLabel).join(", "),
    r.sample_pct < 100 &&
      t(r.keep_errors ? "fwd.sample_errors" : "fwd.sample_only", {
        n: formatNumber(r.sample_pct),
      }),
    r.pii.mode === "raw" && t("fwd.pii_raw_short"),
    r.attributes.length > 0 && t("fwd.ops_n", { n: r.attributes.length }),
  ]
    .filter(Boolean)
    .join(" · ");
}

export function ForwardRules({
  envId,
  destination,
  peer = false,
  canWrite,
  canPreview,
}: {
  envId: string;
  /** the integration's id */
  destination: string;
  /** a Ket peer also takes events and incidents */
  peer?: boolean;
  canWrite: boolean;
  /** the preview reads stored telemetry (analytics:read) */
  canPreview: boolean;
}) {
  const qc = useQueryClient();
  const input = { env_id: envId, destination, limit: 200 };
  const q = useOpQuery<{ rules: ForwardRule[]; next: string | null }>("forward_rules.list", input);
  const [order, setOrder] = useState<string[] | null>(null);
  const [editing, setEditing] = useState<ForwardRule | "new" | null>(null);
  const done = {
    onSuccess: () => {
      setEditing(null);
      toast.success(t("fwd.saved"));
    },
  };
  const create = useOpMutation<ForwardRule>("forward_rules.create", done);
  const update = useOpMutation<ForwardRule>("forward_rules.update", done);
  const quick = useOpMutation<ForwardRule>("forward_rules.create", {
    onSuccess: () => toast.success(t("fwd.saved")),
    onError: (e) => toast.error(e),
  });
  const toggle = useOpMutation<ForwardRule, { env_id: string; id: string; enabled: boolean }>(
    "forward_rules.update",
    { onError: (e) => toast.error(e) },
  );
  const remove = useOpMutation<unknown>("forward_rules.delete", {
    onSuccess: () => toast.success(t("fwd.deleted")),
    onError: (e) => toast.error(e),
  });
  const reorder = useOpMutation<unknown>("forward_rules.reorder", {
    onError: (e) => toast.error(e),
    onSettled: async () => {
      await qc.invalidateQueries({ queryKey: ["forward_rules.list"] });
      setOrder(null);
    },
  });
  const stored = q.data?.rules ?? [];
  // the new order shows at once, the stored one again when the server refused it
  const rules = order ? order.flatMap((id) => stored.find((r) => r.id === id) ?? []) : stored;
  const sort = useReorder(rules, (next) => {
    const ids = next.map((r) => r.id);
    setOrder(ids);
    reorder.mutate({ env_id: envId, destination, ids });
  });
  const everything = () =>
    quick.mutate({
      env_id: envId,
      destination,
      name: t("fwd.everything_name"),
      signals: peer ? [...TELEMETRY, "events", "alerts"] : TELEMETRY,
    });
  const open = (r: ForwardRule | "new") => {
    create.reset();
    update.reset();
    setEditing(r);
  };
  const save = editing === "new" ? create : update;
  const copyOf = (r: ForwardRule) => {
    const { filter, ...rest } = ruleInput(draftOfRule(r));
    quick.mutate({
      env_id: envId,
      destination,
      name: t("fwd.copy_name", { name: r.name }),
      enabled: false,
      ...rest,
      ...(filter ? { filter } : {}),
    });
  };

  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return (
    <Section
      title={t("fwd.rules")}
      variant="bare"
      actions={
        canWrite &&
        rules.length > 0 && (
          <Button size="sm" onClick={() => open("new")}>
            <Plus aria-hidden />
            {t("fwd.new")}
          </Button>
        )
      }
    >
      {q.isPending ? (
        <div className="flex flex-col gap-2 rounded-xl border p-4" aria-busy="true">
          <Skeleton className="h-9 w-full" />
          <Skeleton className="h-9 w-full" />
        </div>
      ) : rules.length === 0 ? (
        <EmptyState
          level={2}
          firstRun
          icon={<Route aria-hidden />}
          title={t("fwd.none")}
          description={t("fwd.none_body")}
          action={
            canWrite && (
              <span className="flex flex-wrap justify-center gap-2">
                <Button size="sm" loading={quick.isPending} onClick={everything}>
                  <Send aria-hidden />
                  {t("fwd.everything")}
                </Button>
                <Button size="sm" variant="outline" onClick={() => open("new")}>
                  <Plus aria-hidden />
                  {t("fwd.new")}
                </Button>
              </span>
            )
          }
        />
      ) : (
        <ol
          aria-label={t("fwd.rules")}
          data-reorder=""
          className="flex flex-col divide-y overflow-hidden rounded-xl border bg-card"
        >
          {rules.map((r, i) => {
            const pending = toggle.isPending && toggle.variables?.id === r.id;
            const actions: ActionList = canWrite
              ? [
                  {
                    id: "edit",
                    label: t("fwd.edit"),
                    icon: <Pencil aria-hidden />,
                    onSelect: () => open(r),
                  },
                  {
                    id: "copy",
                    label: t("fwd.duplicate"),
                    icon: <Copy aria-hidden />,
                    onSelect: () => copyOf(r),
                  },
                  {
                    id: "delete",
                    label: t("fwd.delete"),
                    icon: <Trash2 aria-hidden />,
                    destructive: true,
                    confirm: {
                      title: t("fwd.delete_title", { name: r.name }),
                      description: t("fwd.delete_body"),
                    },
                    onSelect: () => remove.mutateAsync({ env_id: envId, id: r.id }),
                  },
                ]
              : [];
            return (
              <ContextMenu
                key={r.id}
                actions={actions}
                render={<li />}
                {...sort.item(i)}
                className="grid min-h-14 grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-3 px-3 py-2 transition-colors hover:bg-muted/50 data-dragging:opacity-50 data-over:bg-brand-subtle"
              >
                <button
                  type="button"
                  {...(canWrite ? sort.handle(i) : { "aria-disabled": true })}
                  aria-label={t("fwd.move", { name: r.name, n: i + 1 })}
                  className={cn(
                    "press flex h-9 items-center gap-1 rounded-md text-muted-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring",
                    canWrite && "cursor-grab hover:text-foreground active:cursor-grabbing",
                  )}
                >
                  {canWrite && <GripVertical aria-hidden className="size-4" />}
                  <span className="w-5 text-meta tabular-nums">{i + 1}</span>
                </button>
                <button
                  type="button"
                  disabled={!canWrite}
                  onClick={() => open(r)}
                  className="flex min-w-0 flex-col gap-0.5 rounded-md text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
                >
                  <span
                    className={cn(
                      "flex min-w-0 max-w-full items-center gap-2 font-medium text-body",
                      !r.enabled && "text-muted-foreground",
                    )}
                  >
                    <span className="truncate">{r.name}</span>
                    {r.destination.status !== "on" && (
                      <StatusBadge
                        tone="warning"
                        label={t(`fwd.dest_${r.destination.status}` as MessageKey)}
                      />
                    )}
                    {r.last_error && (
                      <StatusBadge
                        tone="error"
                        label={t("fwd.failing")}
                        title={r.last_error}
                        className="shrink-0"
                      />
                    )}
                  </span>
                  <span className="flex min-w-0 max-w-full items-center gap-2 text-meta text-muted-foreground">
                    <span className="shrink-0">{ruleSummary(r)}</span>
                    {r.filter && (
                      <code className="truncate font-mono" title={r.filter}>
                        {r.filter}
                      </code>
                    )}
                  </span>
                </button>
                <span className="flex items-center gap-3">
                  <RuleStats envId={envId} rule={r} />
                  <Switch
                    aria-label={t("fwd.enable_named", { name: r.name })}
                    checked={pending ? !!toggle.variables?.enabled : r.enabled}
                    disabled={!canWrite || pending}
                    onCheckedChange={(enabled) =>
                      toggle.mutate({ env_id: envId, id: r.id, enabled })
                    }
                  />
                  {canWrite && (
                    <ActionMenu
                      actions={actions}
                      label={t("fwd.actions_named", { name: r.name })}
                    />
                  )}
                </span>
              </ContextMenu>
            );
          })}
        </ol>
      )}
      {sort.status}
      <Sheet open={editing !== null} onOpenChange={(o) => !o && setEditing(null)}>
        <SheetPopup className="[--sheet-w:68rem]">
          {editing !== null && (
            <RuleForm
              initial={
                editing === "new"
                  ? emptyRule(peer ? [...TELEMETRY, "events"] : TELEMETRY)
                  : draftOfRule(editing)
              }
              isNew={editing === "new"}
              peer={peer}
              envId={envId}
              destination={destination}
              canPreview={canPreview}
              pending={save.isPending}
              error={save.error}
              onSubmit={(name, d) =>
                editing === "new"
                  ? create.mutate({
                      env_id: envId,
                      destination,
                      name,
                      ...withoutNull(ruleInput(d)),
                    })
                  : update.mutate({ env_id: envId, id: editing.id, name, ...ruleInput(d) })
              }
            />
          )}
        </SheetPopup>
      </Sheet>
    </Section>
  );
}

/** What the rule sent in 24 h: a sparkline and the count. Its room is there from the start. */
function RuleStats({ envId, rule }: { envId: string; rule: ForwardRule }) {
  const q = useOpQuery<Stats>("forward_rules.stats", {
    env_id: envId,
    id: rule.id,
    window: "24h",
  });
  const s = q.data;
  return (
    <span className="hidden w-40 items-center justify-end gap-2 sm:flex">
      {s && (
        <>
          <Sparkline
            width={72}
            height={20}
            values={s.points.map((p) => p.sent)}
            label={t("fwd.spark", { name: rule.name })}
          />
          <span
            className="min-w-14 text-end text-meta text-muted-foreground tabular-nums"
            title={t("fwd.stats_title", {
              sent: formatNumber(s.sent),
              sampled: formatNumber(s.sampled_out),
              dropped: formatNumber(s.dropped),
            })}
          >
            {fmtCompact(s.sent)}
          </span>
        </>
      )}
    </span>
  );
}

const OPS: AttrOp["op"][] = ["drop", "keep_only", "rename", "set"];
const MINUTES = [15, 60, 360, 1440];

function RuleForm({
  initial,
  isNew,
  peer,
  envId,
  destination,
  canPreview,
  pending,
  error,
  onSubmit,
}: {
  initial: RuleDraft;
  isNew: boolean;
  peer: boolean;
  envId: string;
  destination: string;
  canPreview: boolean;
  pending: boolean;
  error: unknown;
  onSubmit: (name: string, d: RuleDraft) => void;
}) {
  const [d, setD] = useState(initial);
  const [minutes, setMinutes] = useState(60);
  const set = <K extends keyof RuleDraft>(k: K, v: RuleDraft[K]) => setD((x) => ({ ...x, [k]: v }));
  const settled = useDebounced(JSON.stringify(ruleInput(d)), 400);
  const rule = useMemo(() => withoutNull(JSON.parse(settled)), [settled]);
  const preview = useOpQuery<Preview>(
    "forward_rules.preview",
    { env_id: envId, destination, rule, sample: { minutes, limit: 100 } },
    {
      enabled: canPreview && d.signals.length > 0,
      retry: false,
      // the last answer stays while the next one loads: the pane never blinks
      placeholderData: (prev) => prev,
    },
  );
  const filterError = filterErrorOf(preview.error) ?? filterErrorOf(error);
  const samples = sampled(d.signals);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    onSubmit(d.name.trim(), d);
  };
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{isNew ? t("fwd.new") : t("fwd.edit")}</SheetTitle>
      </SheetHeader>
      <SheetBody className="grid min-h-0 grid-cols-1 content-start gap-6 lg:grid-cols-[minmax(0,26rem)_minmax(0,1fr)]">
        <div className="flex min-w-0 flex-col gap-5">
          <Field>
            <FieldLabel>{t("fwd.name")}</FieldLabel>
            <Input
              required
              maxLength={200}
              value={d.name}
              onChange={(e) => set("name", e.target.value)}
            />
          </Field>
          <ToggleChips
            label={t("fwd.signals")}
            value={d.signals}
            onChange={(v) => v.length > 0 && set("signals", v)}
            options={[...TELEMETRY, ...(peer ? ["events", "alerts"] : [])].map((s) => ({
              value: s,
              label: signalLabel(s),
            }))}
          />
          <KexField
            label={t("fwd.filter")}
            value={d.filter}
            onChange={(v) => set("filter", v)}
            variables={RULE_VARIABLES}
            error={filterError}
            hint={t("fwd.filter_hint")}
          />
          <div className="flex flex-col gap-3">
            <div className="flex items-center justify-between gap-3">
              <span className="font-medium text-muted-foreground text-sm/4">{t("fwd.sample")}</span>
              <span className="font-medium text-body tabular-nums">
                {formatNumber(samples ? d.sample : 100)}%
              </span>
            </div>
            <Slider
              min={0}
              max={100}
              step={1}
              disabled={!samples}
              value={samples ? d.sample : 100}
              getAriaLabel={() => t("fwd.sample")}
              onValueChange={(v) => set("sample", Array.isArray(v) ? v[0] : v)}
            />
            <Label className="flex items-center justify-between gap-3 font-normal">
              <span className={cn("text-body", !samples && "text-muted-foreground")}>
                {samples ? t("fwd.keep_errors") : t("fwd.not_sampled")}
              </span>
              <Switch
                checked={d.keepErrors}
                disabled={!samples || d.sample >= 100}
                onCheckedChange={(v) => set("keepErrors", v)}
              />
            </Label>
          </div>
          <Field>
            <FieldLabel>{t("fwd.pii")}</FieldLabel>
            <Choice
              label={t("fwd.pii")}
              className="w-full"
              value={d.pii}
              options={(["env_policy", "env_policy_plus", "raw"] as const).map((m) => ({
                value: m,
                label: t(`fwd.pii.${m}`),
              }))}
              onChange={(v) => set("pii", v as PiiMode)}
            />
            {d.pii === "raw" && <FieldDescription>{t("fwd.pii_raw_help")}</FieldDescription>}
          </Field>
          {d.pii === "env_policy_plus" && (
            <Rows
              label={t("fwd.pii_keys")}
              add={t("fwd.pii_add")}
              onAdd={() =>
                set("piiKeys", [...d.piiKeys, { id: nextRow(), key: "", action: "mask" }])
              }
            >
              {d.piiKeys.map((k, i) => (
                <RowLine
                  key={k.id}
                  remove={t("fwd.remove_row", { n: i + 1 })}
                  onRemove={() =>
                    set(
                      "piiKeys",
                      d.piiKeys.filter((x) => x.id !== k.id),
                    )
                  }
                >
                  <Input
                    aria-label={t("fwd.pii_key_n", { n: i + 1 })}
                    placeholder="user.*"
                    className="min-w-0 flex-1 font-mono"
                    value={k.key}
                    onChange={(e) =>
                      set(
                        "piiKeys",
                        d.piiKeys.map((x) => (x.id === k.id ? { ...x, key: e.target.value } : x)),
                      )
                    }
                  />
                  <Choice
                    label={t("fwd.pii_action_n", { n: i + 1 })}
                    className="min-w-24"
                    value={k.action}
                    options={(["mask", "hash", "drop"] as const).map((a) => ({
                      value: a,
                      label: t(`fwd.pii_action.${a}`),
                    }))}
                    onChange={(v) =>
                      set(
                        "piiKeys",
                        d.piiKeys.map((x) =>
                          x.id === k.id ? { ...x, action: v as PiiKey["action"] } : x,
                        ),
                      )
                    }
                  />
                </RowLine>
              ))}
            </Rows>
          )}
          <AttributeOps value={d.ops} onChange={(ops) => set("ops", ops)} />
          <OptionalFields>
            <OptionalField label={t("fwd.include_pulled")} set={d.includePulled}>
              <Label className="flex items-center justify-between gap-3 font-normal">
                <span className="text-body">{t("fwd.include_pulled_help")}</span>
                <Switch
                  checked={d.includePulled}
                  aria-label={t("fwd.include_pulled")}
                  onCheckedChange={(v) => set("includePulled", v)}
                />
              </Label>
            </OptionalField>
            <OptionalField
              label={t("fwd.batch")}
              set={!!(d.maxItems || d.maxBytes || d.maxDelay || d.compression)}
            >
              <div className="grid grid-cols-2 gap-3">
                <NumberField
                  label={t("fwd.max_items")}
                  placeholder="512"
                  max={10_000}
                  value={d.maxItems}
                  onChange={(v) => set("maxItems", v)}
                />
                <NumberField
                  label={t("fwd.max_bytes")}
                  placeholder="1048576"
                  max={8_388_608}
                  value={d.maxBytes}
                  onChange={(v) => set("maxBytes", v)}
                />
                <NumberField
                  label={t("fwd.max_delay")}
                  placeholder="1000"
                  max={30_000}
                  value={d.maxDelay}
                  onChange={(v) => set("maxDelay", v)}
                />
                <Field>
                  <FieldLabel>{t("fwd.compression")}</FieldLabel>
                  <Choice
                    label={t("fwd.compression")}
                    className="w-full"
                    value={d.compression}
                    options={[
                      { value: "", label: t("fwd.compression_auto") },
                      { value: "gzip", label: "gzip" },
                      { value: "none", label: t("fwd.compression_none") },
                    ]}
                    onChange={(v) => set("compression", v as RuleDraft["compression"])}
                  />
                </Field>
              </div>
            </OptionalField>
          </OptionalFields>
        </div>
        <PreviewPane
          q={preview}
          enabled={canPreview}
          broken={!!filterErrorOf(preview.error)}
          minutes={minutes}
          setMinutes={setMinutes}
        />
      </SheetBody>
      <SheetFooter>
        {!!error && !filterErrorOf(error) && <ErrorFix error={error} className="me-auto" />}
        <SheetClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </SheetClose>
        <Button type="submit" loading={pending} disabled={!!filterError}>
          {isNew ? t("fwd.create") : t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

/** The filter's error in a failed preview or save, or null when it failed for another reason. */
export function filterErrorOf(e: unknown): KexError | null {
  if (!(e instanceof ApiError) || e.details?.field !== "filter") return null;
  const { line, col, hint } = e.details as { line?: number; col?: number; hint?: string | null };
  const { message } = kexError(e.message.replace(/^filter:?\s*/, "")) ?? { message: e.message };
  return { message: hint ? `${message} ${hint}` : message, line, col };
}

function NumberField({
  label,
  value,
  placeholder,
  max,
  onChange,
}: {
  label: string;
  value: string;
  placeholder: string;
  max: number;
  onChange: (v: string) => void;
}) {
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input
        type="number"
        min={1}
        max={max}
        placeholder={placeholder}
        value={value}
        onChange={(e) => onChange(e.target.value)}
      />
    </Field>
  );
}

function Rows({
  label,
  add,
  onAdd,
  children,
}: {
  label: string;
  add: string;
  onAdd: () => void;
  children: React.ReactNode;
}) {
  return (
    <fieldset className="flex min-w-0 flex-col gap-2">
      <legend className="mb-2 font-medium text-muted-foreground text-sm/4">{label}</legend>
      {children}
      <Button type="button" size="xs" variant="outline" className="w-fit" onClick={onAdd}>
        <Plus aria-hidden />
        {add}
      </Button>
    </fieldset>
  );
}

function RowLine({
  remove,
  onRemove,
  children,
}: {
  remove: string;
  onRemove: () => void;
  children: React.ReactNode;
}) {
  return (
    <div className="flex min-w-0 items-center gap-1.5">
      {children}
      <Button type="button" size="icon-sm" variant="ghost" aria-label={remove} onClick={onRemove}>
        <X aria-hidden />
      </Button>
    </div>
  );
}

/** The attribute operations, run top to bottom: drop or keep keys (globs), rename one, set one. */
function AttributeOps({ value, onChange }: { value: OpRow[]; onChange: (v: OpRow[]) => void }) {
  const patch = (id: number, p: Partial<OpRow>) =>
    onChange(value.map((o) => (o.id === id ? { ...o, ...p } : o)));
  return (
    <Rows
      label={t("fwd.ops")}
      add={t("fwd.ops_add")}
      onAdd={() =>
        onChange([...value, { id: nextRow(), op: "drop", on: "attributes", a: "", b: "" }])
      }
    >
      {value.map((o, i) => (
        <RowLine
          key={o.id}
          remove={t("fwd.remove_row", { n: i + 1 })}
          onRemove={() => onChange(value.filter((x) => x.id !== o.id))}
        >
          <Choice
            label={t("fwd.op_n", { n: i + 1 })}
            className="min-w-24"
            value={o.op}
            options={OPS.map((v) => ({ value: v, label: t(`fwd.op.${v}`) }))}
            onChange={(v) => patch(o.id, { op: v as OpRow["op"] })}
          />
          <Input
            aria-label={t("fwd.op_key_n", { n: i + 1 })}
            placeholder={o.op === "drop" || o.op === "keep_only" ? "http.request.*, db.*" : "env"}
            className="min-w-0 flex-1 font-mono"
            value={o.a}
            onChange={(e) => patch(o.id, { a: e.target.value })}
          />
          {(o.op === "rename" || o.op === "set") && (
            <>
              <ArrowRight aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
              <Input
                aria-label={t("fwd.op_value_n", { n: i + 1 })}
                placeholder={o.op === "set" ? "production" : "deployment.environment"}
                className="min-w-0 flex-1 font-mono"
                value={o.b}
                onChange={(e) => patch(o.id, { b: e.target.value })}
              />
            </>
          )}
          <Choice
            label={t("fwd.op_on_n", { n: i + 1 })}
            className="min-w-24"
            value={o.on}
            options={[
              { value: "attributes", label: t("fwd.on.attributes") },
              { value: "resource", label: t("fwd.on.resource") },
            ]}
            onChange={(v) => patch(o.id, { on: v as OpRow["on"] })}
          />
        </RowLine>
      ))}
    </Rows>
  );
}

const tenths = (n: number) => formatNumber(Math.round(n * 10) / 10);

const outcome = (i: PreviewItem): { tone: Tone; label: string } =>
  i.dropped_by
    ? {
        tone: i.dropped_by === "sample" ? "warning" : "neutral",
        label: t(`fwd.step.${i.dropped_by}`),
      }
    : i.merged_into != null
      ? { tone: "info", label: t("fwd.step.merged") }
      : { tone: "success", label: t("fwd.step.sent") };

export type Change = { path: string; before?: unknown; after?: unknown };

/** The keys of two item contents that differ, attributes and resource one level deep. Exported for tests. */
export function changesOf(
  before: Record<string, unknown>,
  after: Record<string, unknown> | null,
): Change[] {
  if (!after) return [];
  const flat = (m: Record<string, unknown>) =>
    Object.fromEntries(
      Object.entries(m).flatMap(([k, v]) =>
        (k === "attributes" || k === "resource") && v && typeof v === "object"
          ? Object.entries(v).map(([a, x]) => [`${k === "resource" ? "resource." : ""}${a}`, x])
          : [[k, v]],
      ),
    );
  const a = flat(before);
  const b = flat(after);
  return [...new Set([...Object.keys(a), ...Object.keys(b)])].sort().flatMap((path) =>
    JSON.stringify(a[path]) === JSON.stringify(b[path])
      ? []
      : [
          {
            path,
            ...(path in a ? { before: a[path] } : {}),
            ...(path in b ? { after: b[path] } : {}),
          },
        ],
  );
}

const shown = (v: unknown) => (typeof v === "string" ? v : JSON.stringify(v));

function PreviewPane({
  q,
  enabled,
  broken,
  minutes,
  setMinutes,
}: {
  q: ReturnType<typeof useOpQuery<Preview>>;
  enabled: boolean;
  /** the filter does not compile: its own field says so */
  broken: boolean;
  minutes: number;
  setMinutes: (n: number) => void;
}) {
  const p = q.data;
  return (
    <section
      aria-label={t("fwd.preview")}
      aria-busy={q.isFetching}
      className="flex min-h-96 min-w-0 flex-col gap-3 rounded-xl border bg-background p-4"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-section">{t("fwd.preview")}</h3>
        <Choice
          size="sm"
          label={t("fwd.window")}
          value={String(minutes)}
          options={MINUTES.map((m) => ({
            value: String(m),
            label: t(`fwd.window.${m}` as MessageKey),
          }))}
          onChange={(v) => setMinutes(Number(v))}
        />
      </div>
      {!enabled ? (
        <p className="text-meta text-muted-foreground">{t("fwd.preview_perm")}</p>
      ) : q.isError && !broken ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : !p ? (
        <div className="flex flex-col gap-2">
          <Skeleton className="h-14 w-full" />
          <Skeleton className="h-8 w-full" />
          <Skeleton className="h-8 w-full" />
        </div>
      ) : (
        // greyed while it shows the answer to an older draft
        <div
          className={cn(
            "flex min-w-0 flex-col gap-3 transition-opacity",
            (q.isPlaceholderData || broken) && "opacity-60",
          )}
        >
          <dl className="grid grid-cols-3 gap-2" aria-live="polite">
            {(
              [
                ["sent", p.sent],
                ["sampled_out", p.sampled_out],
                ["unmatched", p.unmatched],
              ] as const
            ).map(([k, n]) => (
              <div key={k} className="flex flex-col rounded-lg bg-muted/60 px-3 py-2">
                <dt className="text-meta text-muted-foreground">{t(`fwd.count.${k}`)}</dt>
                <dd className="font-semibold text-lg tabular-nums">{formatNumber(n)}</dd>
              </div>
            ))}
          </dl>
          {p.estimate && p.estimate.length > 0 && (
            <ul className="flex flex-wrap gap-x-4 gap-y-1 text-meta text-muted-foreground tabular-nums">
              {p.estimate.map((e) => (
                <li key={e.signal}>
                  {t("fwd.estimate", {
                    signal: signalLabel(e.signal),
                    items: tenths(e.items_per_s),
                    of: tenths(e.received_per_s),
                    kb: tenths(e.bytes_per_s / 1024),
                  })}
                </li>
              ))}
            </ul>
          )}
          {p.items.length === 0 ? (
            <EmptyState
              variant="no-results"
              level={2}
              title={t("fwd.preview_none")}
              description={t("fwd.preview_none_body")}
            />
          ) : (
            <ul className="flex min-w-0 flex-col divide-y">
              {p.items.map((i, n) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: the sample has no ids
                <PreviewRow key={n} item={i} />
              ))}
            </ul>
          )}
        </div>
      )}
    </section>
  );
}

function PreviewRow({ item }: { item: PreviewItem }) {
  const o = outcome(item);
  const changes = changesOf(item.before, item.after);
  return (
    <li className={cn("py-1", item.dropped_by && "text-muted-foreground")}>
      <Disclosure
        triggerClassName="min-h-8 rounded-md"
        panelClassName="pb-3"
        title={
          <span className="flex min-w-0 flex-1 items-center gap-2">
            <span
              className={cn("min-w-0 truncate text-body", item.dropped_by && "line-through")}
              title={`${item.service} ${item.name}`}
            >
              <span className="text-muted-foreground">
                {item.service || signalLabel(item.signal)}
              </span>{" "}
              {item.name || text(item.before.body)}
            </span>
            <span className="ms-auto flex shrink-0 items-center gap-2">
              {changes.length > 0 && (
                <span className="text-meta text-muted-foreground tabular-nums">
                  {t("fwd.changes_n", { n: changes.length })}
                </span>
              )}
              <StatusBadge tone={o.tone} label={o.label} />
            </span>
          </span>
        }
      >
        {changes.length > 0 ? (
          <table className="w-full table-fixed text-meta">
            <caption className="sr-only">{t("fwd.changes")}</caption>
            <thead className="text-start text-muted-foreground">
              <tr>
                <th className="w-2/5 py-1 text-start font-medium">{t("fwd.key")}</th>
                <th className="py-1 text-start font-medium">{t("fwd.before")}</th>
                <th className="py-1 text-start font-medium">{t("fwd.after")}</th>
              </tr>
            </thead>
            <tbody className="font-mono">
              {changes.map((c) => (
                <tr key={c.path} className="border-t">
                  <td className="truncate py-1 pe-2" title={c.path}>
                    {c.path}
                  </td>
                  <td className="truncate py-1 pe-2 text-destructive-foreground">
                    {"before" in c ? shown(c.before) : "—"}
                  </td>
                  <td className="truncate py-1 text-success-foreground">
                    {"after" in c ? shown(c.after) : "—"}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        ) : (
          <p className="text-meta text-muted-foreground">
            {item.dropped_by
              ? t(`fwd.why.${item.dropped_by}`)
              : item.merged_into != null
                ? t("fwd.why.merged", { n: item.merged_into + 1 })
                : t("fwd.why.unchanged")}{" "}
            <Ago at={item.time} />
          </p>
        )}
      </Disclosure>
    </li>
  );
}
