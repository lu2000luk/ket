// The KRM config editor (26 §5.2, §26, #557): a form generated from the agent's JSON Schema (krm_config.schema),
// shared by a node's Config tab and the profile editor. On a node every key shows its value and where it comes
// from (default, environment, a profile, this node, krm.toml), with a reset to the inherited value and a lock
// against local overrides; a JSON view edits the same draft. Saving sends a patch (krm_config.update) and shows
// when the agent acked; ignored local overrides, the diff against the applied version and the history with
// rollback sit beside the form. Filter lists are checked as globs or `/regex/` and tested against the inventory.
import { History, Lock as LockIcon, LockOpen, RotateCcw, TriangleAlert } from "lucide-react";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { fmtNumber } from "@/components/charts/format";
import { Choice } from "@/components/data/parts";
import { CodeEditor } from "@/components/editor";
import { Panel, SectionHeader } from "@/components/page";
import { Ago } from "@/components/scripts/parts";
import { ConfirmButton } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { ApiError } from "@/lib/api/client";
import { type MessageKey, t } from "@/lib/i18n";
import {
  applyPatch,
  asLock,
  DURATION_RE,
  diffPatch,
  type FormNode,
  filterKeeps,
  formTree,
  getPath,
  INTERVAL_PRESETS,
  inventoryItems,
  isLocked,
  type KrmConfig,
  keyLabel,
  type Lock,
  monitorSets,
  type Profile,
  patternError,
  setPath,
  sourceOf,
  toggleLock,
} from "@/lib/nodes";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

type Obj = Record<string, unknown>;
type Version = NonNullable<Out<"krm_config.versions">["versions"]>[number];
type CatalogCollector = { name?: string; filters?: { dimension?: string; label?: string }[] };

/** What the form reads and writes; the node and the profile editors each provide one. */
export interface FormAdapter {
  value: (path: string[]) => unknown;
  set: (path: string[], v: unknown) => void;
  /** undo this level's value of the key (back to the inherited one) */
  reset?: (path: string[]) => void;
  overridden: (path: string[]) => boolean;
  source?: (path: string[]) => string | null;
  locked?: (path: string[]) => boolean;
  toggleLock?: (path: string[]) => void;
  errors: Map<string, string>;
  readOnly: boolean;
  /** the node's inventory, for the filter test */
  inventory?: unknown;
  collectors?: CatalogCollector[];
}

const SOURCE_KEYS: Record<string, MessageKey> = {
  default: "nodes.source_default",
  env: "nodes.source_env",
  monitor: "nodes.source_monitor",
  local: "nodes.source_local",
};

export function sourceText(src: string | null, profiles: Map<string, string>): string | null {
  if (!src) return null;
  if (src.startsWith("profile:")) {
    const id = src.slice("profile:".length);
    return t("nodes.source_profile", { name: profiles.get(id) ?? id });
  }
  return SOURCE_KEYS[src] ? t(SOURCE_KEYS[src]) : src;
}

/** Validation problems of an API error: dotted path → message. */
export function problemsOf(e: unknown): Map<string, string> {
  const out = new Map<string, string>();
  if (!(e instanceof ApiError)) return out;
  const list = (e.details?.errors ?? e.details?.problems) as
    | { path?: string; message?: string }[]
    | undefined;
  for (const p of list ?? []) if (p.path) out.set(p.path, p.message ?? "");
  return out;
}

// ---- the form ---------------------------------------------------------------------------------------------------------

export function SchemaForm({ schema, adapter }: { schema: unknown; adapter: FormAdapter }) {
  const tree = useMemo(() => formTree(schema), [schema]);
  const fields = tree.filter((n) => n.kind !== "group" && n.kind !== "lock");
  const groups = tree.filter((n) => n.kind === "group");
  return (
    <div className="grid grid-cols-[repeat(auto-fit,minmax(min(100%,28rem),1fr))] items-start gap-6">
      {fields.length > 0 && (
        <FormCard title={t("nodes.general")}>
          <FieldGrid nodes={fields} adapter={adapter} />
        </FormCard>
      )}
      {groups.map((g) => (
        <FormCard key={g.key} title={keyLabel(g.key)} wide={g.key === "collectors"}>
          <GroupBody node={g} adapter={adapter} />
        </FormCard>
      ))}
    </div>
  );
}

function FormCard({
  title,
  wide,
  children,
}: {
  title: string;
  wide?: boolean;
  children: ReactNode;
}) {
  return (
    <section className={cn("flex min-w-0 flex-col gap-3", wide && "col-span-full")}>
      <SectionHeader title={title} />
      <Panel className="p-4">{children}</Panel>
    </section>
  );
}

function GroupBody({ node, adapter }: { node: FormNode; adapter: FormAdapter }) {
  const kids = node.children ?? [];
  const fields = kids.filter((n) => n.kind !== "group");
  const groups = kids.filter((n) => n.kind === "group");
  return (
    <div className="flex flex-col gap-4">
      {fields.length > 0 && <FieldGrid nodes={fields} adapter={adapter} />}
      {groups.length > 0 && (
        <div className="flex flex-col divide-y">
          {groups.map((g) => (
            <SubGroup key={g.key} node={g} adapter={adapter} />
          ))}
        </div>
      )}
    </div>
  );
}

/** A nested group (one collector, the OTLP settings): a disclosure; a collector shows its switch in the row. */
function SubGroup({ node, adapter }: { node: FormNode; adapter: FormAdapter }) {
  const enabled = node.children?.find((c) => c.key === "enabled" && c.kind === "boolean");
  const rest = { ...node, children: node.children?.filter((c) => c !== enabled) };
  const set = adapter.overridden(node.path);
  return (
    <div className="flex min-w-0 items-start gap-3 py-2">
      <Disclosure
        className="min-w-0 flex-1"
        title={
          <span className="flex items-center gap-2">
            {keyLabel(node.key)}
            {set && (
              <span className="size-1.5 rounded-full bg-brand" title={t("nodes.changed_here")}>
                <span className="sr-only">{t("nodes.changed_here")}</span>
              </span>
            )}
          </span>
        }
        panelClassName="pt-3"
      >
        <GroupBody node={rest} adapter={adapter} />
      </Disclosure>
      {enabled && (
        <Switch
          aria-label={t("nodes.enabled_named", { name: keyLabel(node.key) })}
          checked={
            (adapter.value(enabled.path) as boolean | null | undefined) ??
            (enabled.default as boolean | undefined) ??
            true
          }
          disabled={adapter.readOnly}
          onCheckedChange={(v) => adapter.set(enabled.path, v)}
          className="mt-1"
        />
      )}
    </div>
  );
}

const WIDE: FormNode["kind"][] = ["list", "map", "filters", "json", "multi"];

function FieldGrid({ nodes, adapter }: { nodes: FormNode[]; adapter: FormAdapter }) {
  return (
    <div className="grid grid-cols-[repeat(auto-fill,minmax(min(100%,14rem),1fr))] gap-x-4 gap-y-4">
      {nodes.map((n) => (
        <FieldRow key={n.path.join(".")} node={n} adapter={adapter} />
      ))}
    </div>
  );
}

const shown = (v: unknown) =>
  v == null ? "" : typeof v === "object" ? JSON.stringify(v) : String(v);

function FieldRow({ node, adapter }: { node: FormNode; adapter: FormAdapter }) {
  const id = `krm-${node.path.join("-")}`;
  const dotted = node.path.join(".");
  const value = adapter.value(node.path);
  const src = adapter.source?.(node.path) ?? null;
  const locked = adapter.locked?.(node.path) ?? false;
  const over = adapter.overridden(node.path);
  const error = adapter.errors.get(dotted);
  return (
    <div
      className={cn("flex min-w-0 flex-col gap-1.5", WIDE.includes(node.kind) && "col-span-full")}
    >
      <div className="flex min-h-6 min-w-0 items-center gap-1.5">
        <label
          htmlFor={id}
          className="min-w-0 truncate font-medium text-body text-muted-foreground"
          title={node.description}
        >
          {keyLabel(node.key)}
        </label>
        {src && (
          <span
            className={cn(
              "shrink-0 truncate text-micro",
              over ? "text-brand-text" : "text-muted-foreground",
            )}
          >
            {src}
          </span>
        )}
        <span className="ms-auto flex shrink-0 items-center">
          {adapter.toggleLock && !adapter.readOnly && (
            <Button
              size="icon-xs"
              variant="ghost"
              aria-pressed={locked}
              aria-label={
                locked ? t("nodes.unlock", { key: dotted }) : t("nodes.lock", { key: dotted })
              }
              onClick={() => adapter.toggleLock?.(node.path)}
            >
              {locked ? <LockIcon aria-hidden /> : <LockOpen aria-hidden />}
            </Button>
          )}
          {over && adapter.reset && !adapter.readOnly && (
            <Button
              size="icon-xs"
              variant="ghost"
              aria-label={t("nodes.reset_key", { key: dotted })}
              onClick={() => adapter.reset?.(node.path)}
            >
              <RotateCcw aria-hidden />
            </Button>
          )}
        </span>
      </div>
      <Control id={id} node={node} value={value} adapter={adapter} />
      {error && <p className="text-destructive-foreground text-xs">{error}</p>}
    </div>
  );
}

function Control({
  id,
  node,
  value,
  adapter,
}: {
  id: string;
  node: FormNode;
  value: unknown;
  adapter: FormAdapter;
}) {
  const ro = adapter.readOnly;
  const set = (v: unknown) => adapter.set(node.path, v);
  const placeholder = shown(node.default);
  switch (node.kind) {
    case "boolean":
      return (
        <Switch
          id={id}
          checked={
            (value as boolean | null | undefined) ?? (node.default as boolean | undefined) ?? false
          }
          disabled={ro}
          onCheckedChange={set}
        />
      );
    case "enum":
      return (
        <Choice
          label={keyLabel(node.key)}
          value={shown(value ?? node.default)}
          options={(node.options ?? []).map((o) => ({ value: o, label: o }))}
          onChange={set}
          className="w-full"
        />
      );
    case "multi":
      return (
        <Picker
          multiple
          label={keyLabel(node.key)}
          options={(node.options ?? []).map((o) => ({ value: o, label: o }))}
          value={Array.isArray(value) ? (value as string[]) : []}
          onChange={set}
          placeholder={placeholder || undefined}
          disabled={ro}
        />
      );
    case "duration":
      return (
        <DurationInput
          id={id}
          value={value}
          placeholder={placeholder}
          disabled={ro}
          onChange={set}
        />
      );
    case "integer":
    case "number":
      return (
        <NumberInput
          id={id}
          value={value}
          placeholder={placeholder}
          disabled={ro}
          integer={node.kind === "integer"}
          onChange={set}
        />
      );
    case "string":
      return (
        <TextInput
          id={id}
          value={typeof value === "string" ? value : ""}
          placeholder={placeholder}
          disabled={ro}
          onChange={(v) => set(v === "" ? undefined : v)}
        />
      );
    case "list":
      return (
        <LinesInput
          id={id}
          value={Array.isArray(value) ? (value as string[]).join("\n") : ""}
          disabled={ro}
          onChange={(text) =>
            set(
              text
                .split("\n")
                .map((s) => s.trim())
                .filter(Boolean),
            )
          }
        />
      );
    case "map":
      return (
        <LinesInput
          id={id}
          value={Object.entries((value as Obj | undefined) ?? {})
            .map(([k, v]) => `${k}=${v}`)
            .join("\n")}
          placeholder="role=web"
          disabled={ro}
          onChange={(text) => {
            const out: Obj = {};
            for (const line of text.split("\n")) {
              const i = line.indexOf("=");
              if (i > 0) out[line.slice(0, i).trim()] = line.slice(i + 1).trim();
            }
            set(out);
          }}
        />
      );
    case "filters":
      return <FiltersInput node={node} value={value} adapter={adapter} onChange={set} />;
    default:
      return <JsonInput id={id} value={value} disabled={ro} onChange={set} />;
  }
}

/** A text input that keeps the typed text while it is invalid (the stored value only changes when it parses). */
function useDraft(outer: string) {
  const [text, setText] = useState(outer);
  useEffect(() => setText(outer), [outer]);
  return [text, setText] as const;
}

function DurationInput({
  id,
  value,
  placeholder,
  disabled,
  onChange,
}: {
  id: string;
  value: unknown;
  placeholder: string;
  disabled: boolean;
  onChange: (v: unknown) => void;
}) {
  const [text, setText] = useDraft(shown(value));
  const bad = text !== "" && !DURATION_RE.test(text);
  return (
    <>
      <Input
        id={id}
        value={text}
        list="krm-intervals"
        placeholder={placeholder}
        disabled={disabled}
        aria-invalid={bad || undefined}
        className="font-mono"
        onChange={(e) => {
          const v = e.target.value.trim();
          setText(v);
          if (v === "") onChange(undefined);
          else if (DURATION_RE.test(v)) onChange(/^[0-9]+$/.test(v) ? Number(v) : v);
        }}
      />
      {bad && <p className="text-destructive-foreground text-xs">{t("nodes.duration_invalid")}</p>}
    </>
  );
}

/** The interval presets (100 ms..1 h) every duration input offers. */
export function IntervalPresets() {
  return (
    <datalist id="krm-intervals">
      {INTERVAL_PRESETS.map((p) => (
        <option key={p} value={p} />
      ))}
    </datalist>
  );
}

function NumberInput({
  id,
  value,
  placeholder,
  disabled,
  integer,
  onChange,
}: {
  id: string;
  value: unknown;
  placeholder: string;
  disabled: boolean;
  integer: boolean;
  onChange: (v: unknown) => void;
}) {
  const [text, setText] = useDraft(shown(value));
  return (
    <Input
      id={id}
      type="number"
      step={integer ? 1 : "any"}
      value={text}
      placeholder={placeholder ? fmtNumber(Number(placeholder)) : undefined}
      disabled={disabled}
      className="tabular-nums"
      onChange={(e) => {
        setText(e.target.value);
        const n = Number(e.target.value);
        if (e.target.value === "") onChange(undefined);
        else if (Number.isFinite(n)) onChange(integer ? Math.trunc(n) : n);
      }}
    />
  );
}

function TextInput({
  id,
  value,
  placeholder,
  disabled,
  onChange,
}: {
  id: string;
  value: string;
  placeholder: string;
  disabled: boolean;
  onChange: (v: string) => void;
}) {
  const [text, setText] = useDraft(value);
  return (
    <Input
      id={id}
      value={text}
      placeholder={placeholder}
      disabled={disabled}
      onChange={(e) => {
        setText(e.target.value);
        onChange(e.target.value);
      }}
    />
  );
}

function LinesInput({
  id,
  value,
  placeholder,
  disabled,
  onChange,
}: {
  id?: string;
  value: string;
  placeholder?: string;
  disabled: boolean;
  onChange: (text: string) => void;
}) {
  const [text, setText] = useDraft(value);
  return (
    <Textarea
      id={id}
      rows={2}
      value={text}
      placeholder={placeholder}
      disabled={disabled}
      className="font-mono"
      onChange={(e) => {
        setText(e.target.value);
        onChange(e.target.value);
      }}
    />
  );
}

function JsonInput({
  id,
  value,
  disabled,
  onChange,
}: {
  id: string;
  value: unknown;
  disabled: boolean;
  onChange: (v: unknown) => void;
}) {
  const [text, setText] = useDraft(value === undefined ? "" : JSON.stringify(value, null, 2));
  let bad = false;
  try {
    if (text.trim()) JSON.parse(text);
  } catch {
    bad = true;
  }
  return (
    <>
      <Textarea
        id={id}
        rows={3}
        value={text}
        placeholder="{}"
        disabled={disabled}
        aria-invalid={bad || undefined}
        className="font-mono"
        onChange={(e) => {
          setText(e.target.value);
          try {
            onChange(e.target.value.trim() ? JSON.parse(e.target.value) : undefined);
          } catch {
            // kept as typed until it parses
          }
        }}
      />
      {bad && <p className="text-destructive-foreground text-xs">{t("nodes.json_invalid")}</p>}
    </>
  );
}

type FilterSpec = { include?: string[] | null; exclude?: string[] | null };

/** A collector's include/exclude lists per dimension, each pattern checked, tested against the inventory. */
function FiltersInput({
  node,
  value,
  adapter,
  onChange,
}: {
  node: FormNode;
  value: unknown;
  adapter: FormAdapter;
  onChange: (v: unknown) => void;
}) {
  const collector = node.path[node.path.length - 2];
  const dims = (adapter.collectors?.find((c) => c.name === collector)?.filters ?? [])
    .map((f) => f.dimension)
    .filter((d): d is string => !!d);
  const current = (value as Record<string, FilterSpec> | undefined) ?? {};
  const all = [...new Set([...dims, ...Object.keys(current)])];
  if (!all.length)
    return <p className="text-meta text-muted-foreground">{t("nodes.no_filters")}</p>;
  const setSide = (dim: string, side: "include" | "exclude", text: string) => {
    const list = text
      .split("\n")
      .map((s) => s.trim())
      .filter(Boolean);
    const spec = { ...(current[dim] ?? {}), [side]: list.length ? list : undefined };
    const clean = Object.fromEntries(Object.entries(spec).filter(([, v]) => v !== undefined));
    const next = { ...current, [dim]: clean };
    if (!Object.keys(clean).length) delete next[dim];
    onChange(Object.keys(next).length ? next : undefined);
  };
  return (
    <div className="flex flex-col gap-3">
      {all.map((dim) => {
        const spec = current[dim] ?? {};
        const items = inventoryItems(adapter.inventory, dim);
        const errs = [...(spec.include ?? []), ...(spec.exclude ?? [])]
          .map((p) => [p, patternError(p)] as const)
          .filter(([, e]) => e);
        const kept = items?.filter((i) => filterKeeps(spec, i));
        return (
          <div key={dim} className="grid gap-2 sm:grid-cols-[8rem_1fr_1fr]">
            <span className="pt-1.5 font-mono text-mono text-muted-foreground">{dim}</span>
            <LinesInput
              value={(spec.include ?? []).join("\n")}
              placeholder={t("nodes.include")}
              disabled={adapter.readOnly}
              onChange={(text) => setSide(dim, "include", text)}
            />
            <LinesInput
              value={(spec.exclude ?? []).join("\n")}
              placeholder={t("nodes.exclude")}
              disabled={adapter.readOnly}
              onChange={(text) => setSide(dim, "exclude", text)}
            />
            {errs.map(([p, e]) => (
              <p
                key={p}
                className="text-destructive-foreground text-xs sm:col-start-2 sm:col-span-2"
              >
                {t("nodes.pattern_invalid", { pattern: p, error: e ?? "" })}
              </p>
            ))}
            {items && items.length > 0 && kept && (
              <p className="text-meta text-muted-foreground sm:col-start-2 sm:col-span-2">
                {t("nodes.filter_keeps", { n: kept.length, total: items.length })}
                {kept.length > 0 && (
                  <span className="ms-1 font-mono text-mono">{kept.slice(0, 8).join(", ")}</span>
                )}
              </p>
            )}
          </div>
        );
      })}
    </div>
  );
}

// ---- the node's editor ------------------------------------------------------------------------------------------------

function useSchema(envId: string) {
  return useOpQuery<{ schema: unknown }>(
    "krm_config.schema",
    { env_id: envId },
    { staleTime: Number.POSITIVE_INFINITY },
  );
}

function useCollectors(envId: string) {
  const q = useOpQuery<{ collectors?: CatalogCollector[] }>(
    "krm_metrics.catalog",
    { env_id: envId },
    { staleTime: Number.POSITIVE_INFINITY },
  );
  return q.data?.collectors;
}

function useProfileNames(envId: string) {
  const q = useOpQuery<{ profiles: Profile[] }>("krm_profiles.list", { env_id: envId, limit: 100 });
  return useMemo(
    () => new Map((q.data?.profiles ?? []).map((p) => [p.id ?? "", p.name ?? ""])),
    [q.data],
  );
}

/** "Waiting for the agent", "Applied", "Rejected" for the newest version. */
function AckState({ cfg, online }: { cfg: KrmConfig; online: boolean }) {
  const v = cfg.version;
  if (!v) return null;
  const n = t("nodes.version_n", { n: v.version ?? 0 });
  if (v.acked_at && v.ack_ok === false)
    return (
      <StatusBadge
        tone="error"
        label={`${n} · ${t("nodes.rejected")}`}
        title={v.ack_error ?? undefined}
      />
    );
  if (v.acked_at) return <StatusBadge tone="success" label={`${n} · ${t("nodes.applied")}`} />;
  return (
    <StatusBadge
      tone={online ? "info" : "neutral"}
      label={`${n} · ${online ? t("nodes.waiting_ack") : t("nodes.applies_on_connect")}`}
    />
  );
}

export function NodeConfigEditor({
  envId,
  monitor,
  online,
  inventory,
  readOnly,
}: {
  envId: string;
  monitor: string;
  online: boolean;
  inventory?: unknown;
  readOnly: boolean;
}) {
  const schema = useSchema(envId);
  const collectors = useCollectors(envId);
  const profiles = useProfileNames(envId);
  const q = useOpQuery<KrmConfig>(
    "krm_config.get",
    { env_id: envId, monitor },
    {
      // after a push, poll until the agent acks (only while it is connected)
      refetchInterval: (s) =>
        online && s.state.data?.version && !s.state.data.version.acked_at ? 2000 : false,
    },
  );
  const [patch, setPatch] = useState<Obj>({});
  // locks are a monitor field (krm_monitors.update), saved with the patch
  const [lockDraft, setLockDraft] = useState<Lock | null>(null);
  const [view, setView] = useState<"form" | "json">("form");
  const [summary, setSummary] = useState("");
  const [errors, setErrors] = useState<Map<string, string>>(new Map());
  const [diffOpen, setDiffOpen] = useState(false);
  const [historyOpen, setHistoryOpen] = useState(false);
  const update = useOpMutation<KrmConfig>("krm_config.update");
  const updateMonitor = useOpMutation("krm_monitors.update");
  const [saving, setSaving] = useState(false);
  const discard = () => {
    setPatch({});
    setLockDraft(null);
    setErrors(new Map());
  };
  const onSave = async () => {
    setSaving(true);
    try {
      if (lockDraft) await updateMonitor.mutateAsync({ env_id: envId, monitor, lock: lockDraft });
      if (Object.keys(patch).length)
        await update.mutateAsync({
          env_id: envId,
          monitor,
          patch,
          ...(summary.trim() ? { summary: summary.trim() } : {}),
        });
      discard();
      setSummary("");
      toast.success(t("nodes.config_saved"));
    } catch (e) {
      setErrors(problemsOf(e));
      toast.error(e);
    } finally {
      setSaving(false);
    }
  };

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (schema.isError) return <QueryError error={schema.error} retry={() => schema.refetch()} />;
  if (!q.data || !schema.data) return <Skeleton className="h-96 w-full" />;
  const cfg = q.data;
  const base = (cfg.config ?? {}) as Obj;
  const draft = applyPatch(base, patch) as Obj;
  const dirty = Object.keys(patch).length > 0 || lockDraft != null;
  const lock = lockDraft ?? asLock(cfg.lock);
  const sources = (cfg.sources ?? {}) as Record<string, string>;
  const adapter: FormAdapter = {
    value: (p) => getPath(draft, p),
    set: (p, v) => setPatch((x) => setPath(x, p, v === undefined ? null : v)),
    reset: (p) => setPatch((x) => setPath(x, p, null)),
    overridden: (p) => getPath(patch, p) !== undefined || monitorSets(sources, p),
    source: (p) =>
      getPath(patch, p) !== undefined
        ? t("nodes.source_unsaved")
        : // a map's own keys carry the sources (labels.role): "This node" when any of them is set here
          sourceText(
            sourceOf(sources, p) ?? (monitorSets(sources, p) ? "monitor" : null),
            profiles,
          ),
    locked: (p) => isLocked(lock, p.join(".")),
    toggleLock: (p) => setLockDraft(toggleLock(lock, p.join("."))),
    errors,
    readOnly,
    inventory,
    collectors,
  };
  const ignored = cfg.local?.ignored ?? [];
  return (
    <div className="flex min-w-0 flex-col gap-6">
      <IntervalPresets />
      <div className="flex flex-wrap items-center gap-2">
        <Tabs value={view} onValueChange={(v) => setView(v as "form" | "json")}>
          <TabsList variant="segmented" aria-label={t("nodes.config_view")}>
            <TabsTab value="form">{t("nodes.form")}</TabsTab>
            <TabsTab value="json">JSON</TabsTab>
          </TabsList>
        </Tabs>
        <AckState cfg={cfg} online={online} />
        <span className="ms-auto flex items-center gap-2">
          <Button variant="outline" size="sm" onClick={() => setDiffOpen(true)}>
            {t("nodes.diff_applied")}
          </Button>
          <Button variant="outline" size="sm" onClick={() => setHistoryOpen(true)}>
            <History aria-hidden />
            {t("nodes.history")}
          </Button>
        </span>
      </div>
      {cfg.config_error && (
        <p className="flex items-start gap-2 rounded-lg border border-destructive/40 px-3 py-2 text-body">
          <TriangleAlert
            aria-hidden
            className="mt-0.5 size-4 shrink-0 text-destructive-foreground"
          />
          {t("nodes.config_error", { error: cfg.config_error })}
        </p>
      )}
      {ignored.length > 0 && (
        <Panel className="flex flex-col gap-2 p-4">
          <h3 className="text-section">{t("nodes.ignored_overrides")}</h3>
          <ul className="flex flex-col gap-1 text-body">
            {ignored.map((i) => (
              <li key={i.key} className="flex flex-wrap items-baseline gap-2">
                <span className="font-mono text-mono">{i.key}</span>
                <span className="text-muted-foreground">
                  {t(`nodes.ignored_${i.reason ?? "invalid"}` as MessageKey)}
                  {i.error ? ` · ${i.error}` : ""}
                </span>
              </li>
            ))}
          </ul>
        </Panel>
      )}
      {view === "form" ? (
        <SchemaForm schema={schema.data.schema} adapter={adapter} />
      ) : (
        <JsonView
          base={base}
          draft={draft}
          readOnly={readOnly}
          onPatch={(p) => setPatch((p as Obj | undefined) ?? {})}
        />
      )}
      {errors.size > 0 && (
        <ul className="flex flex-col gap-1 text-destructive-foreground text-xs">
          {[...errors].map(([p, m]) => (
            <li key={p}>
              <span className="font-mono">{p}</span>: {m}
            </li>
          ))}
        </ul>
      )}
      {dirty && !readOnly && (
        <SaveBar
          summary={summary}
          onSummary={setSummary}
          pending={saving}
          onDiscard={discard}
          onSave={() => void onSave()}
        />
      )}
      <DiffDialog envId={envId} monitor={monitor} open={diffOpen} onOpenChange={setDiffOpen} />
      <HistorySheet
        envId={envId}
        monitor={monitor}
        open={historyOpen}
        onOpenChange={setHistoryOpen}
        readOnly={readOnly}
      />
    </div>
  );
}

function JsonView({
  base,
  draft,
  readOnly,
  onPatch,
}: {
  base: Obj;
  draft: Obj;
  readOnly: boolean;
  onPatch: (p: unknown) => void;
}) {
  const [text, setText] = useState(() => JSON.stringify(draft, null, 2));
  const [bad, setBad] = useState(false);
  return (
    <div className="flex flex-col gap-2">
      <CodeEditor
        language="json"
        label={t("nodes.config_json")}
        value={text}
        readOnly={readOnly}
        grow={{ min: 320, max: 720 }}
        onChange={(v) => {
          setText(v);
          try {
            onPatch(diffPatch(base, JSON.parse(v)));
            setBad(false);
          } catch {
            setBad(true);
          }
        }}
      />
      {bad && <p className="text-destructive-foreground text-xs">{t("nodes.json_invalid")}</p>}
    </div>
  );
}

export function SaveBar({
  summary,
  onSummary,
  pending,
  onDiscard,
  onSave,
}: {
  summary?: string;
  onSummary?: (s: string) => void;
  pending: boolean;
  onDiscard: () => void;
  onSave: () => void;
}) {
  return (
    <div className="sticky bottom-4 z-10 flex flex-wrap items-center gap-2 rounded-xl border bg-popover px-4 py-2.5">
      <span className="text-body text-muted-foreground">{t("settings.unsaved")}</span>
      {onSummary && (
        <Input
          size="sm"
          value={summary ?? ""}
          onChange={(e) => onSummary(e.target.value)}
          placeholder={t("nodes.change_summary")}
          aria-label={t("nodes.change_summary")}
          maxLength={500}
          className="min-w-0 flex-1 sm:max-w-sm"
        />
      )}
      <span className="ms-auto flex items-center gap-2">
        <Button variant="outline" size="sm" onClick={onDiscard}>
          {t("nodes.discard")}
        </Button>
        <Button size="sm" loading={pending} onClick={onSave}>
          {t("common.save")}
        </Button>
      </span>
    </div>
  );
}

type Change = { path?: string; op?: string; from?: unknown; to?: unknown };

function DiffDialog({
  envId,
  monitor,
  open,
  onOpenChange,
}: {
  envId: string;
  monitor: string;
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const q = useOpQuery<{ from?: Version | null; to?: Version | null; changes?: Change[] }>(
    "krm_config.diff",
    { env_id: envId, monitor },
    { enabled: open },
  );
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>
            {q.data?.from && q.data.to
              ? t("nodes.diff_title", {
                  from: q.data.from.version ?? 0,
                  to: q.data.to.version ?? 0,
                })
              : t("nodes.diff_applied")}
          </DialogTitle>
        </DialogHeader>
        <DialogPanel>
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : !q.data ? (
            <Skeleton className="h-24 w-full" />
          ) : (q.data.changes ?? []).length === 0 ? (
            <EmptyState variant="no-results" title={t("nodes.no_changes")} />
          ) : (
            <DiffList changes={q.data.changes ?? []} />
          )}
        </DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

export function DiffList({ changes }: { changes: Change[] }) {
  return (
    <ul className="flex flex-col divide-y rounded-xl border">
      {changes.map((c) => (
        <li
          key={c.path}
          className="grid gap-1 px-3 py-2 text-body sm:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]"
        >
          <span className="min-w-0 truncate font-mono text-mono sm:col-span-2" title={c.path}>
            {c.path}
          </span>
          <span
            className="min-w-0 truncate font-mono text-mono text-destructive-foreground line-through"
            title={shown(c.from)}
          >
            {c.op === "added" ? "—" : shown(c.from)}
          </span>
          <span
            className="min-w-0 truncate font-mono text-mono text-success-foreground"
            title={shown(c.to)}
          >
            {c.op === "removed" ? "—" : shown(c.to)}
          </span>
        </li>
      ))}
    </ul>
  );
}

function HistorySheet({
  envId,
  monitor,
  open,
  onOpenChange,
  readOnly,
}: {
  envId: string;
  monitor: string;
  open: boolean;
  onOpenChange: (o: boolean) => void;
  readOnly: boolean;
}) {
  const q = useOpQuery<{ versions: Version[] }>(
    "krm_config.versions",
    { env_id: envId, monitor, limit: 50 },
    { enabled: open },
  );
  const rollback = useOpMutation("krm_config.rollback", {
    onSuccess: () => toast.success(t("nodes.rolled_back")),
    onError: (e) => toast.error(e),
  });
  const versions = (q.data?.versions ?? []).filter((v): v is NonNullable<Version> => v != null);
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup size="sm">
        <SheetHeader>
          <SheetTitle>{t("nodes.history")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-1">
          {q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} className="" />
          ) : !q.data ? (
            <Skeleton className="h-40 w-full" />
          ) : (
            versions.map((v, i) => (
              <div
                key={v.id}
                className="flex min-h-12 items-center gap-3 rounded-xl px-2 py-1.5 hover:bg-muted"
              >
                <span className="w-10 shrink-0 text-meta text-muted-foreground tabular-nums">
                  v{v.version}
                </span>
                <span className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate text-body">
                    {v.summary || t("nodes.config_changed")}
                  </span>
                  <span className="flex items-center gap-2 text-meta text-muted-foreground">
                    <Ago at={v.created_at} />
                    {v.acked_at &&
                      (v.ack_ok === false ? (
                        <span
                          className="text-destructive-foreground"
                          title={v.ack_error ?? undefined}
                        >
                          {t("nodes.rejected")}
                        </span>
                      ) : (
                        <span>{t("nodes.applied")}</span>
                      ))}
                  </span>
                </span>
                {i > 0 && !readOnly && (
                  <ConfirmButton
                    size="xs"
                    variant="ghost"
                    label={t("nodes.rollback")}
                    title={t("nodes.rollback_title", { n: v.version ?? "" })}
                    description={t("nodes.rollback_body")}
                    pending={rollback.isPending && rollback.variables?.version === v.id}
                    onConfirm={() => rollback.mutate({ env_id: envId, monitor, version: v.id })}
                  />
                )}
              </div>
            ))
          )}
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

// ---- the profile editor -------------------------------------------------------------------------------------------------

/** A profile's partial config in the same form (no sources or locks: a profile sets keys or leaves them). */
export function ProfileConfigEditor({
  envId,
  config,
  onChange,
  errors,
  readOnly,
}: {
  envId: string;
  config: Obj;
  onChange: (c: Obj) => void;
  errors: Map<string, string>;
  readOnly: boolean;
}) {
  const schema = useSchema(envId);
  const collectors = useCollectors(envId);
  if (schema.isError)
    return <QueryError error={schema.error} retry={() => schema.refetch()} className="" />;
  if (!schema.data) return <Skeleton className="h-64 w-full" />;
  const adapter: FormAdapter = {
    value: (p) => getPath(config, p),
    set: (p, v) => onChange(setPath(config, p, v)),
    reset: (p) => onChange(setPath(config, p, undefined)),
    overridden: (p) => getPath(config, p) !== undefined,
    source: (p) => (getPath(config, p) !== undefined ? t("nodes.source_this_profile") : null),
    errors,
    readOnly,
    collectors,
  };
  return (
    <>
      <IntervalPresets />
      <SchemaForm schema={schema.data.schema} adapter={adapter} />
    </>
  );
}
