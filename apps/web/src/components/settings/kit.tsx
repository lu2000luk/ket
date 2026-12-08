// Building blocks of the settings, compliance and admin pages (#104, 08 §2.5): page/section chrome, a query
// boundary, a field-spec form that sends only the changed fields (so each save is one tidy audit row), and a
// confirm button for destructive or egress Ops.

import { type UseQueryResult, useQueryClient } from "@tanstack/react-query";
import { Code, Ellipsis, FlaskConical, Globe, SlidersHorizontal, Trash2 } from "lucide-react";
import {
  type ComponentProps,
  type FormEvent,
  lazy,
  type ReactNode,
  Suspense,
  useId,
  useRef,
  useState,
} from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { CreateWithAgent } from "@/components/agent/create-with-agent";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import {
  type Crumb,
  Page,
  PageHeader,
  Section as PageSection,
  type PageTab,
  Panel,
} from "@/components/page";
import type { EditorHandle } from "@/components/sql/sql-editor";
import { QueryError, useDelayed } from "@/components/states";
import { StatusBadge as SharedStatusBadge } from "@/components/status-badge";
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
import { CopyValue } from "@/components/ui/copy-value";
import { DialogClose, DialogFooter, DialogPanel } from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { JsonInspector, parseJsonish } from "@/components/ui/json-inspector";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import {
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { type OpInput, type OpName, useOpMutation } from "@/lib/api";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { editorContext, schemaLines, useInsertTarget } from "@/lib/insert-target";
import { ENV_SWITCHES } from "@/lib/session";
import { activeDialect, type SqlSchema } from "@/lib/sql";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

// Monaco stays out of every settings chunk until a form has a SQL field
const SqlEditor = lazy(() => import("@/components/sql/sql-editor"));

/**
 * A settings page (DESIGN.md "Forms and settings"): one title, then sections flowing in a responsive grid of cards
 * (one column on narrow screens, two or more on wide ones); a section holding a table or list spans the full row.
 * The page is never capped: readable widths live inside the cards (the field grid).
 */
export function SettingsPage({
  title,
  description,
  actions,
  meta,
  breadcrumb,
  tabs,
  agentChange,
  children,
}: {
  title: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  meta?: ReactNode;
  breadcrumb?: Crumb[];
  tabs?: PageTab[];
  /** the object (or settings singleton) whose latest agent change shows under the header; env pages only */
  agentChange?: ComponentProps<typeof AgentChangeLine>;
  children: ReactNode;
}) {
  return (
    <Page className="gap-8">
      <PageHeader
        title={title}
        description={description}
        actions={actions}
        meta={meta}
        breadcrumb={breadcrumb}
        tabs={tabs}
      />
      {agentChange && <AgentChangeLine {...agentChange} />}
      <SettingsGrid>{children}</SettingsGrid>
    </Page>
  );
}

/**
 * The settings card grid (DESIGN.md "Forms and settings"): auto-fit columns of at least 28rem, so one card alone
 * takes the whole row; a Section spans the row when it holds a table or is `wide`/`bare`, anything else always does.
 */
export function SettingsGrid({ children }: { children: ReactNode }) {
  return (
    <div className="grid grid-cols-[repeat(auto-fit,minmax(min(100%,28rem),1fr))] items-start gap-6 [&>*:not([data-slot=settings-section])]:col-span-full">
      {children}
    </div>
  );
}

/**
 * A titled settings group: the title and one-line description above, the content in one hairline panel.
 * `variant`: `panel` pads the content, `flush` leaves the padding to it (a SettingsForm with its save bar, a list),
 * `bare` draws no panel (a DataGrid frames itself; no card in card). In the page's card grid a section spans the
 * full row when it is `bare`, `wide` or holds a table.
 */
export function Section({
  title,
  description,
  actions,
  variant = "panel",
  tone,
  wide,
  children,
}: {
  /** omitted when the section is the page's one main block (never repeat the page title) */
  title?: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  variant?: "panel" | "flush" | "bare";
  /** `danger` outlines the panel for irreversible actions */
  tone?: "danger";
  /** spans the page's full row (lists, editors, wide content) */
  wide?: boolean;
  children: ReactNode;
}) {
  return (
    <PageSection
      data-slot="settings-section"
      title={title}
      description={description}
      actions={actions}
      className={cn(
        "min-w-0 has-[table]:col-span-full",
        (variant === "bare" || wide) && "col-span-full",
      )}
    >
      {variant === "bare" ? (
        children
      ) : (
        <Panel
          className={cn(
            // a SettingsForm brings its own padding and save bar
            variant === "panel" && "p-4 has-[>[data-slot=settings-form]]:p-0",
            tone === "danger" && "border-destructive/40",
          )}
        >
          {children}
        </Panel>
      )}
    </PageSection>
  );
}

/** Label / value pairs (an entity's facts: ids, times, states), two columns, wraps long values. */
export function Facts({
  items,
  className,
}: {
  items: [ReactNode, ReactNode, boolean?][];
  className?: string;
}) {
  return (
    <dl
      className={cn(
        "grid grid-cols-[minmax(7rem,max-content)_minmax(0,1fr)] gap-x-6 gap-y-2 text-body",
        className,
      )}
    >
      {items.map(([k, v, mono], i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: positional facts
        <div key={i} className="contents" data-copy-row>
          <dt className="text-muted-foreground">{k}</dt>
          <dd className={cn("min-w-0 break-words", mono && "font-mono text-mono")}>
            {mono && (typeof v === "string" || typeof v === "number") && v !== "" ? (
              <CopyValue value={String(v)} label={typeof k === "string" ? k : undefined} />
            ) : (
              (v ?? "—")
            )}
          </dd>
        </div>
      ))}
    </dl>
  );
}

/**
 * Nothing for the first 200 ms, then a skeleton shaped like a form, the inline error (403 → no access) on failure,
 * else `children(data)`. A failed background refetch keeps the last data on screen under a small notice instead of
 * blanking the page.
 */
export function Loaded<T>({
  q,
  children,
  rows = 3,
}: {
  q: UseQueryResult<T>;
  children: (data: T) => ReactNode;
  /** skeleton lines */
  rows?: number;
}) {
  const show = useDelayed(q.isPending);
  if (q.isPending)
    return (
      <div role="status" aria-busy="true" aria-label={t("state.loading")}>
        {show && (
          <div className="flex flex-col gap-4 p-1">
            {Array.from({ length: rows }, (_, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: placeholder rows
              <div key={i} className="flex flex-col gap-2">
                <Skeleton className="h-3 w-24" />
                <Skeleton className="h-8 w-full max-w-md" />
              </div>
            ))}
          </div>
        )}
      </div>
    );
  if (q.isError && q.data === undefined)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  return (
    <>
      {q.isError && (
        <p role="status" className="mb-3 flex items-center gap-2 text-meta text-muted-foreground">
          {t("settings.stale")}
          <Button size="xs" variant="ghost" onClick={() => q.refetch()}>
            {t("state.retry")}
          </Button>
        </p>
      )}
      {children(q.data as T)}
    </>
  );
}

const ENV_KIND_ICONS = {
  production: Globe,
  staging: FlaskConical,
  development: Code,
  custom: SlidersHorizontal,
} as const;

export const envKinds = () =>
  (["production", "staging", "development", "custom"] as const).map((k) => {
    const Icon = ENV_KIND_ICONS[k];
    return { value: k, label: t(`env.${k}`), icon: <Icon aria-hidden /> };
  });

/** The behaviour switches as `bool` fields named by switch (environments.create / update `behaviour`). */
export const envSwitchFields = (visible?: FieldSpec["visible"]): FieldSpec[] =>
  ENV_SWITCHES.map((k) => ({
    name: k,
    label: t(`settings.switch_${k}`),
    help: t(`settings.switch_${k}_help`),
    kind: "bool",
    visible,
  }));

/** An environment kind with its accent dot (production red, staging amber; DESIGN.md "Color"). */
export function EnvKind({ kind }: { kind: string | null | undefined }) {
  if (!kind) return <span className="text-muted-foreground">—</span>;
  return (
    <span data-env-kind={kind} className="inline-flex items-center gap-1.5">
      <span aria-hidden className="size-2 shrink-0 rounded-full bg-(--env-accent)" />
      {t(`env.${kind}` as "env.production")}
    </span>
  );
}

export const when = (iso: string | null | undefined) => (iso ? formatDateTime(iso) : "—");

/** A relative time ("3 h ago") with the absolute time on hover (DESIGN.md checklist 24). */
export function Ago({ at, className }: { at: string | null | undefined; className?: string }) {
  if (!at) return <span className="text-muted-foreground">—</span>;
  return (
    <time dateTime={at} title={formatDateTime(at)} className={cn("tabular-nums", className)}>
      {formatAgo(at)}
    </time>
  );
}

export function StatusBadge({ status }: { status: string | null | undefined }) {
  // the status word as sent (tests and docs name it), with the shared dot tone
  return <SharedStatusBadge status={status} label={status ?? undefined} />;
}

/**
 * A mutation with the standard toasts: `message` replaces "Saved" for actions that are not saves (test, replay,
 * reload); null shows no success toast (the page shows the result inline).
 */
export function useSave<T = unknown>(
  name: OpName,
  done?: (data: T) => void,
  message: string | null = t("settings.saved"),
) {
  const qc = useQueryClient();
  return useOpMutation<T>(name, {
    onSuccess: async (data) => {
      if (message) toast.success(message);
      // names, slugs and environments shown by the shell come from /me; refetched before `done` so a navigation to
      // a renamed slug finds it (route guards read the cached /me)
      // members.*: demoting yourself changes the permissions the shell reads from /me
      if (/^(orgs|projects|environments|members)\./.test(name))
        await qc.refetchQueries({ queryKey: ["me"] });
      done?.(data);
    },
    onError: (e) => toast.error(e),
  });
}

// --- field-spec form -------------------------------------------------------------------------------------------

export type FieldKind =
  | "text"
  | "secret"
  | "number"
  | "bool"
  | "select"
  | "lines"
  /** several of `options` (a Picker), sent as an array */
  | "multi"
  /** a time of day, HH:MM */
  | "time"
  | "json"
  | "textarea"
  /** the shared SQL editor (highlighting, completion from `schema`) */
  | "sql";

export interface FieldSpec {
  name: string;
  label: string;
  kind: FieldKind;
  help?: string;
  options?: { value: string; label: string; icon?: ReactNode }[];
  /** number/text/json: empty sends null instead of leaving the field out (also when it had a value: a clear) */
  nullable?: boolean;
  required?: boolean;
  min?: number;
  max?: number;
  /** number: input step; default "any" so fractions pass the browser's constraint check */
  step?: number | "any";
  placeholder?: string;
  /** textarea: monospaced (SQL, code) */
  mono?: boolean;
  /** text that runs long (URLs): a full row of the field grid instead of a column */
  wide?: boolean;
  /** short text (a duration): as narrow as a number input */
  short?: boolean;
  /** sql: views and columns for completion */
  schema?: SqlSchema;
  /** sql: a "Create with agent" button; the agent reads the purpose, dialect, views and text (owner item 16) */
  agent?: { label: string; purpose: string; dialect: string; prompt: string };
  /** rarely used: hidden behind a "+ <label>" chip until it has a value (DESIGN.md "Opinionated forms") */
  optional?: boolean;
  /** shown only while this holds for the form's current values (e.g. switches for one select value) */
  visible?: (draft: Record<string, string | boolean>) => boolean;
  /** read-only while the rest of the form is editable (e.g. a value an env var locks) */
  readOnly?: boolean;
}

type Draft = Record<string, string | boolean>;

function toDraft(fields: FieldSpec[], value: Record<string, unknown>): Draft {
  const d: Draft = {};
  for (const f of fields) {
    const v = value[f.name];
    if (f.kind === "bool") d[f.name] = !!v;
    else if (f.kind === "secret") d[f.name] = "";
    else if (f.kind === "lines" || f.kind === "multi")
      d[f.name] = Array.isArray(v) ? v.join("\n") : "";
    else if (f.kind === "json") d[f.name] = v == null ? "" : JSON.stringify(v, null, 2);
    else d[f.name] = v == null ? "" : String(v);
  }
  return d;
}

/**
 * The values of `draft` that differ from `value`, parsed per kind; `errors` names the fields that do not parse.
 * Exported for tests.
 */
export function changedFields(
  fields: FieldSpec[],
  value: Record<string, unknown>,
  draft: Draft,
): { changes: Record<string, unknown>; errors: Record<string, string> } {
  const changes: Record<string, unknown> = {};
  const errors: Record<string, string> = {};
  for (const f of fields) {
    const raw = draft[f.name];
    let parsed: unknown;
    const had = value[f.name] != null && value[f.name] !== "";
    // an emptied field that had a value is a clear (null); a required one is an error
    const empty = () => {
      if (f.required) errors[f.name] = t("settings.required");
      return f.nullable || had ? null : undefined;
    };
    if (f.kind === "bool") parsed = raw === true;
    else if (typeof raw !== "string") continue;
    else if (f.kind === "secret") {
      if (raw) changes[f.name] = raw;
      continue;
    } else if (f.kind === "number") {
      if (raw.trim() === "") parsed = empty();
      else if (Number.isFinite(Number(raw))) parsed = Number(raw);
      else errors[f.name] = t("settings.not_a_number");
    } else if (f.kind === "lines" || f.kind === "multi")
      parsed = raw
        .split("\n")
        .map((s) => s.trim())
        .filter(Boolean);
    else if (f.kind === "json") {
      if (raw.trim() === "") parsed = empty();
      else
        try {
          parsed = JSON.parse(raw);
        } catch {
          errors[f.name] = t("settings.bad_json");
        }
    } else parsed = raw === "" ? empty() : raw;
    if (f.name in errors || parsed === undefined) continue;
    const before = value[f.name] ?? (f.kind === "lines" || f.kind === "multi" ? [] : null);
    if (JSON.stringify(parsed) !== JSON.stringify(before)) changes[f.name] = parsed;
  }
  return { changes, errors };
}

/** True when `next` is a smaller retention than `before` (null/absent is unlimited). Exported for tests. */
export function shortensRetention(before: unknown, next: unknown): boolean {
  if (typeof next !== "number") return false;
  return typeof before !== "number" || next < before;
}

export function SettingsForm({
  fields,
  value,
  onSave,
  pending,
  disabled,
  saveLabel,
  extra,
  layout = "panel",
  hint,
  dialog,
  children,
}: {
  fields: FieldSpec[];
  value: Record<string, unknown>;
  onSave: (changes: Record<string, unknown>) => void;
  pending?: boolean;
  disabled?: boolean;
  saveLabel?: string;
  /** changes made outside the fields (e.g. an event picker), sent with the next save */
  extra?: Record<string, unknown>;
  /** `panel`: padded fields over a save bar (inside a Section); `plain`: fields and a button (dialogs, sheets) */
  layout?: "panel" | "plain";
  /** a line in the save bar (where the setting applies, who can change it) */
  hint?: ReactNode;
  /** inside a `DialogPopup`: the fields in its panel, Cancel and the save button in its footer (DESIGN.md "Dialogs") */
  dialog?: boolean;
  /** content above the fields (dialog mode), e.g. a picker whose value goes in `extra` */
  children?: ReactNode;
}) {
  const [initial] = useState<Draft>(() => toDraft(fields, value));
  const [draft, setDraft] = useState<Draft>(initial);
  const [errors, setErrors] = useState<Record<string, string>>({});
  // Reset remounts the fields: the SQL editor only takes its value when created
  const [resets, setResets] = useState(0);
  const set = (name: string, v: string | boolean) => setDraft((d) => ({ ...d, [name]: v }));
  const dirty =
    JSON.stringify(draft) !== JSON.stringify(initial) || Object.keys(extra ?? {}).length > 0;

  function submit(e: FormEvent) {
    e.preventDefault();
    const r = changedFields(fields, value, draft);
    setErrors(r.errors);
    if (Object.keys(r.errors).length) return;
    const changes = { ...r.changes, ...extra };
    if (Object.keys(changes).length === 0) {
      toast.success(t("settings.no_changes"));
      return;
    }
    onSave(changes);
  }

  // an optional field that already had a value takes its place in the field grid; the chips hold only the unset ones
  const rare = (f: FieldSpec) =>
    f.optional && (initial[f.name] === "" || initial[f.name] === false);
  const inputs = (
    <>
      {children}
      {fields
        .filter((f) => !rare(f) && (f.visible?.(draft) ?? true))
        .map((f) => (
          <FieldInput
            key={`${f.name}-${resets}`}
            spec={f}
            value={draft[f.name]}
            error={errors[f.name]}
            disabled={disabled}
            onChange={(v) => set(f.name, v)}
          />
        ))}
      {fields.some(rare) && (
        <div className="col-span-full">
          <OptionalFields>
            {fields.filter(rare).map((f) => (
              <OptionalField
                key={f.name}
                label={f.label}
                set={(draft[f.name] !== "" && draft[f.name] !== false) || !!errors[f.name]}
                onOpen={f.kind === "bool" ? () => set(f.name, true) : undefined}
              >
                <FieldInput
                  spec={f}
                  value={draft[f.name]}
                  error={errors[f.name]}
                  disabled={disabled}
                  onChange={(v) => set(f.name, v)}
                />
              </OptionalField>
            ))}
          </OptionalFields>
        </div>
      )}
    </>
  );
  const save = (
    <Button type="submit" loading={pending}>
      {saveLabel ?? t("common.save")}
    </Button>
  );

  if (dialog)
    return (
      <form onSubmit={submit}>
        <DialogPanel className="flex flex-col gap-4">{inputs}</DialogPanel>
        <DialogFooter>
          <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
          {!disabled && save}
        </DialogFooter>
      </form>
    );
  if (layout === "plain")
    return (
      <form className="flex flex-col gap-5" onSubmit={submit}>
        {inputs}
        {!disabled && <div>{save}</div>}
      </form>
    );
  return (
    <form data-slot="settings-form" className="flex flex-col" onSubmit={submit}>
      {/* the field grid: short fields side by side as the card widens, long ones (FieldInput) on a full row */}
      <div className="@container p-4">
        <div className="grid gap-x-6 gap-y-5 @2xl:grid-cols-2 @5xl:grid-cols-3">{inputs}</div>
      </div>
      {(!disabled || hint) && (
        <div className="flex min-h-12 flex-wrap items-center justify-between gap-x-4 gap-y-2 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          <p className="min-w-0 text-meta text-muted-foreground" aria-live="polite">
            {dirty && !disabled ? t("settings.unsaved") : hint}
          </p>
          {!disabled && (
            <div className="ms-auto flex items-center gap-2">
              {dirty && (
                <Button
                  type="button"
                  variant="ghost"
                  onClick={() => {
                    setDraft(initial);
                    setErrors({});
                    setResets((n) => n + 1);
                  }}
                >
                  {t("settings.reset")}
                </Button>
              )}
              {save}
            </div>
          )}
        </div>
      )}
    </form>
  );
}

function SqlField({
  spec: f,
  text,
  onChange,
  err,
}: {
  spec: FieldSpec;
  text: string;
  onChange: (v: string) => void;
  err: ReactNode;
}) {
  const editor = useRef<EditorHandle | null>(null);
  const live = useRef(text);
  live.current = text;
  const target = useId();
  const a = f.agent;
  useInsertTarget(
    a
      ? {
          id: target,
          language: "sql",
          label: a.label,
          get: () => live.current,
          set: (s) => (editor.current ? editor.current.setText(s) : onChange(s)),
          context: () =>
            editorContext({
              purpose: a.purpose,
              dialect: a.dialect,
              language: "sql",
              text: live.current,
              schema: schemaLines(f.schema),
            }),
        }
      : null,
  );
  return (
    <Field className="col-span-full">
      <div className="flex w-full items-center justify-between gap-2">
        <FieldLabel>{f.label}</FieldLabel>
        {a && <CreateWithAgent target={target} prompt={a.prompt} className="-my-1" />}
      </div>
      <div className="h-40 w-full overflow-hidden rounded-lg border">
        <Suspense fallback={<Skeleton className="h-full w-full rounded-none" />}>
          <SqlEditor
            value={text}
            onChange={onChange}
            onRun={() => {}}
            schema={f.schema}
            dialect="ketql"
            active={activeDialect(f.schema)}
            label={f.label}
            onReady={(h) => {
              editor.current = h;
            }}
          />
        </Suspense>
      </div>
      {f.help && <FieldDescription>{f.help}</FieldDescription>}
      {err}
    </Field>
  );
}

function FieldInput({
  spec: f,
  value,
  error,
  disabled: formDisabled,
  onChange,
}: {
  spec: FieldSpec;
  value: string | boolean | undefined;
  error?: string;
  disabled?: boolean;
  onChange: (v: string | boolean) => void;
}) {
  const id = useId();
  const disabled = formDisabled || f.readOnly;
  const err = error && (
    <p id={`${id}-err`} role="alert" className="text-destructive-foreground text-xs">
      {error}
    </p>
  );
  if (f.kind === "bool")
    return (
      <Field className="col-span-full flex-row items-start gap-3">
        <Switch
          id={id}
          aria-label={f.label}
          checked={value === true}
          disabled={disabled}
          onCheckedChange={(c) => onChange(c)}
        />
        <div className="flex flex-col gap-1">
          <FieldLabel htmlFor={id}>{f.label}</FieldLabel>
          {f.help && <FieldDescription>{f.help}</FieldDescription>}
        </div>
      </Field>
    );
  if (f.kind === "select")
    return (
      <Field>
        <FieldLabel>{f.label}</FieldLabel>
        <Select
          items={f.options ?? []}
          value={typeof value === "string" ? value : ""}
          disabled={disabled}
          onValueChange={(v) => onChange(String(v ?? ""))}
        >
          <SelectTrigger aria-label={f.label}>
            {f.options?.some((o) => o.icon) ? (
              <SelectIconValue items={f.options} placeholder={f.placeholder} />
            ) : (
              <SelectValue placeholder={f.placeholder} />
            )}
          </SelectTrigger>
          <SelectPopup>
            {(f.options ?? []).map((o) => (
              <SelectItem key={o.value} value={o.value} icon={o.icon}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
        {f.help && <FieldDescription>{f.help}</FieldDescription>}
        {err}
      </Field>
    );
  const text = typeof value === "string" ? value : "";
  if (f.kind === "multi")
    return (
      <Field>
        <FieldLabel>{f.label}</FieldLabel>
        <Picker
          multiple
          label={f.label}
          className="w-full"
          placeholder={f.placeholder}
          options={f.options ?? []}
          disabled={disabled}
          value={text.split("\n").filter(Boolean)}
          onChange={(v) => onChange(v.join("\n"))}
        />
        {f.help && <FieldDescription>{f.help}</FieldDescription>}
        {err}
      </Field>
    );
  if (f.kind === "sql") return <SqlField spec={f} text={text} onChange={onChange} err={err} />;
  const long = f.kind === "lines" || f.kind === "json" || f.kind === "textarea";
  return (
    // long fields take a full row of the field grid
    <Field className={long || f.wide ? "col-span-full" : undefined}>
      <FieldLabel>{f.label}</FieldLabel>
      {long ? (
        <Textarea
          value={text}
          rows={f.kind === "json" ? 6 : 3}
          className={f.kind === "json" || f.kind === "lines" || f.mono ? "font-mono" : undefined}
          placeholder={f.placeholder}
          disabled={disabled}
          aria-invalid={!!error || undefined}
          aria-describedby={error ? `${id}-err` : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      ) : (
        <Input
          value={text}
          type={
            f.kind === "number" || f.kind === "time"
              ? f.kind
              : f.kind === "secret"
                ? "password"
                : "text"
          }
          autoComplete={f.kind === "secret" ? "new-password" : "off"}
          min={f.min}
          max={f.max}
          step={f.kind === "number" ? (f.step ?? "any") : undefined}
          required={f.required}
          placeholder={
            f.kind === "secret" ? (f.placeholder ?? t("settings.secret_unchanged")) : f.placeholder
          }
          disabled={disabled}
          className={f.kind === "number" || f.kind === "time" || f.short ? "max-w-48" : undefined}
          aria-invalid={!!error || undefined}
          aria-describedby={error ? `${id}-err` : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {f.help && <FieldDescription>{f.help}</FieldDescription>}
      {err}
    </Field>
  );
}

/** Saves `fields` of the value `get` returns through `update` (both take `input`). */
export function OpSettings({
  value,
  fields,
  update,
  input,
  canWrite,
  onSaved,
}: {
  value: Record<string, unknown>;
  fields: FieldSpec[];
  update: OpName;
  input: OpInput;
  canWrite: boolean;
  onSaved?: (data: unknown) => void;
}) {
  const save = useSave(update, onSaved);
  return (
    <SettingsForm
      // a saved value resets the draft
      key={JSON.stringify(value)}
      fields={fields}
      value={value}
      disabled={!canWrite}
      pending={save.isPending}
      onSave={(changes) => save.mutate({ ...input, ...changes })}
    />
  );
}

// --- confirm ----------------------------------------------------------------------------------------------------

/**
 * A controlled confirmation (opened from a button or a row menu). `typed`: irreversible actions wait until that
 * text is typed (DESIGN.md "States").
 */
export function ConfirmDialog({
  open,
  onOpenChange,
  title,
  description,
  confirmLabel,
  onConfirm,
  pending,
  destructive = true,
  typed,
  extra,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: string;
  confirmLabel?: string;
  onConfirm: () => void;
  pending?: boolean;
  destructive?: boolean;
  typed?: string;
  /** a field the action takes (a reason), above the typed confirmation */
  extra?: ReactNode;
}) {
  const [text, setText] = useState("");
  const typedId = useId();
  return (
    <AlertDialog
      open={open}
      onOpenChange={(o) => {
        if (o) setText("");
        onOpenChange(o);
      }}
    >
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle className="[overflow-wrap:anywhere]">{title}</AlertDialogTitle>
          <AlertDialogDescription>{description}</AlertDialogDescription>
        </AlertDialogHeader>
        {extra && <div className="px-6 pb-2">{extra}</div>}
        {typed && (
          <div className="flex flex-col gap-2 px-6 pb-2">
            <label htmlFor={typedId} className="text-body">
              {t("settings.type_to_confirm", { text: typed })}
            </label>
            <Input
              id={typedId}
              value={text}
              autoComplete="off"
              className="font-mono"
              onChange={(e) => setText(e.target.value)}
            />
          </div>
        )}
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant={destructive ? "destructive" : "default"}
            loading={pending}
            disabled={typed !== undefined && text !== typed}
            onClick={() => {
              onOpenChange(false);
              onConfirm();
            }}
          >
            {confirmLabel ?? t("common.confirm")}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}

/** A button that asks first, then runs `onConfirm` (destructive, egress or production changes). */
export function ConfirmButton({
  label,
  title,
  description,
  confirmLabel,
  onConfirm,
  pending,
  variant = "destructive-outline",
  disabled,
  ariaLabel,
  typed,
  size = "sm",
}: {
  label: string;
  title: string;
  description: string;
  confirmLabel?: string;
  onConfirm: () => void;
  pending?: boolean;
  variant?: "destructive-outline" | "outline" | "destructive" | "default" | "ghost";
  disabled?: boolean;
  ariaLabel?: string;
  /** irreversible actions: the confirm button waits until this text is typed */
  typed?: string;
  size?: "sm" | "default";
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <Button
        size={size}
        variant={variant}
        loading={pending}
        disabled={disabled}
        aria-label={ariaLabel}
        onClick={() => setOpen(true)}
      >
        {label}
      </Button>
      <ConfirmDialog
        open={open}
        onOpenChange={setOpen}
        title={title}
        description={description}
        confirmLabel={confirmLabel}
        onConfirm={onConfirm}
        destructive={!(variant === "outline" || variant === "default" || variant === "ghost")}
        typed={typed}
      />
    </>
  );
}

/**
 * A page header's destructive action (DESIGN.md "Page header": destructive actions live in the `⋯` menu, never as
 * loose red buttons): an icon menu with the one destructive item, confirmed like ConfirmButton.
 */
export function DangerMenu({
  label,
  title,
  description,
  onConfirm,
  pending,
  typed,
}: {
  label: string;
  title: string;
  description: string;
  onConfirm: () => void;
  pending?: boolean;
  typed?: string;
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <Menu>
        <MenuTrigger
          render={
            <Button
              size="icon"
              variant="ghost"
              loading={pending}
              aria-label={t("settings.more_actions")}
              title={t("settings.more_actions")}
            />
          }
        >
          <Ellipsis aria-hidden />
        </MenuTrigger>
        <MenuPopup align="end">
          <MenuItem variant="destructive" onClick={() => setOpen(true)}>
            <Trash2 aria-hidden />
            {label}
          </MenuItem>
        </MenuPopup>
      </Menu>
      <ConfirmDialog
        open={open}
        onOpenChange={setOpen}
        title={title}
        description={description}
        confirmLabel={label}
        onConfirm={onConfirm}
        destructive
        typed={typed}
      />
    </>
  );
}

/** A secret shown once (identity secret, webhook signing secret) with a copy button. */
export function ShownOnce({ label, secret }: { label: string; secret: string }) {
  return (
    <div className="flex flex-col gap-2 rounded-xl border border-warning/40 bg-warning/8 p-4">
      <p className="font-medium text-body">{label}</p>
      <code className="break-all font-mono text-mono">{secret}</code>
      <div>
        <Button
          size="sm"
          variant="outline"
          onClick={async () => {
            try {
              await navigator.clipboard.writeText(secret);
              toast.success(t("settings.copied"));
            } catch {
              toast.error(new Error(t("keys.copy_failed")));
            }
          }}
        >
          {t("settings.copy")}
        </Button>
      </div>
    </div>
  );
}

/** JSON as a tree, read-only (a body stored as JSON text is parsed first). */
export function JsonView({ value, label }: { value: unknown; label: string }) {
  return <JsonInspector value={parseJsonish(value)} label={label} />;
}

/** Read-only code or data, keyboard-scrollable. */
export function CodeBlock({ label, text }: { label: string; text: string }) {
  return (
    <figure aria-label={label}>
      <pre
        className="max-h-96 overflow-auto rounded-lg border bg-muted/50 p-3 font-mono text-mono"
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be reachable by keyboard
        tabIndex={0}
      >
        {text}
      </pre>
    </figure>
  );
}
