// Building blocks of the settings, compliance and admin pages (#104, 08 §2.5): page/section chrome, a query
// boundary, a field-spec form that sends only the changed fields (so each save is one tidy audit row), and a
// confirm button for destructive or egress Ops.

import { type UseQueryResult, useQueryClient } from "@tanstack/react-query";
import { type ComponentProps, type FormEvent, type ReactNode, useId, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Page, PageHeader } from "@/components/page";
import { QueryError } from "@/components/states";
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
import { Card, CardDescription, CardHeader, CardPanel } from "@/components/ui/card";
import { DialogClose, DialogFooter, DialogPanel } from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { type OpInput, type OpName, useOpMutation } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export function SettingsPage({
  title,
  description,
  actions,
  agentChange,
  children,
}: {
  title: string;
  description?: string;
  actions?: ReactNode;
  /** the object (or settings singleton) whose latest agent change shows under the header; env pages only */
  agentChange?: ComponentProps<typeof AgentChangeLine>;
  children: ReactNode;
}) {
  return (
    <Page width="reading">
      <PageHeader title={title} description={description} actions={actions} />
      {agentChange && <AgentChangeLine {...agentChange} />}
      {children}
    </Page>
  );
}

export function Section({
  title,
  description,
  actions,
  children,
}: {
  /** omitted when the card is the page's one main block (never repeat the page title) */
  title?: string;
  description?: string;
  actions?: ReactNode;
  children: ReactNode;
}) {
  return (
    <Card>
      {(title || actions) && (
        <CardHeader className="flex flex-row flex-wrap items-start gap-4">
          <div className="flex min-w-0 flex-1 flex-col gap-1">
            {/* CardTitle's look on a real heading (its default tag is a div) */}
            {title && <h2 className="break-words text-section">{title}</h2>}
            {description && <CardDescription>{description}</CardDescription>}
          </div>
          {actions}
        </CardHeader>
      )}
      <CardPanel>{children}</CardPanel>
    </Card>
  );
}

/**
 * Skeleton while pending, the inline error (403 → no access) on failure, else `children(data)`. A failed background
 * refetch keeps the last data on screen under a small notice instead of blanking the page.
 */
export function Loaded<T>({
  q,
  children,
}: {
  q: UseQueryResult<T>;
  children: (data: T) => ReactNode;
}) {
  if (q.isPending)
    return (
      <div role="status" aria-busy="true" aria-label={t("state.loading")}>
        <Skeleton className="h-24 w-full" />
      </div>
    );
  if (q.isError && q.data === undefined)
    return <QueryError error={q.error} retry={() => q.refetch()} />;
  return (
    <>
      {q.isError && (
        <p role="status" className="mb-3 flex items-center gap-2 text-muted-foreground text-xs">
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

export const envKinds = () =>
  (["production", "staging", "development", "custom"] as const).map((k) => ({
    value: k,
    label: t(`env.${k}`),
  }));

export const when = (iso: string | null | undefined) => (iso ? formatDateTime(iso) : "—");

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
      if (/^(orgs|projects|environments)\./.test(name))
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
  | "json"
  | "textarea";

export interface FieldSpec {
  name: string;
  label: string;
  kind: FieldKind;
  help?: string;
  options?: { value: string; label: string }[];
  /** number/text/json: empty sends null instead of leaving the field out (also when it had a value: a clear) */
  nullable?: boolean;
  required?: boolean;
  min?: number;
  max?: number;
  /** number: input step; default "any" so fractions pass the browser's constraint check */
  step?: number | "any";
  placeholder?: string;
  /** rarely used: hidden behind a "+ <label>" chip until it has a value (DESIGN.md "Opinionated forms") */
  optional?: boolean;
}

type Draft = Record<string, string | boolean>;

function toDraft(fields: FieldSpec[], value: Record<string, unknown>): Draft {
  const d: Draft = {};
  for (const f of fields) {
    const v = value[f.name];
    if (f.kind === "bool") d[f.name] = !!v;
    else if (f.kind === "secret") d[f.name] = "";
    else if (f.kind === "lines") d[f.name] = Array.isArray(v) ? v.join("\n") : "";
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
    } else if (f.kind === "lines")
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
    const before = value[f.name] ?? (f.kind === "lines" ? [] : null);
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
  /** inside a `DialogPopup`: the fields in its panel, Cancel and the save button in its footer (DESIGN.md "Dialogs") */
  dialog?: boolean;
  /** content above the fields (dialog mode), e.g. a picker whose value goes in `extra` */
  children?: ReactNode;
}) {
  const [draft, setDraft] = useState<Draft>(() => toDraft(fields, value));
  const [errors, setErrors] = useState<Record<string, string>>({});
  const set = (name: string, v: string | boolean) => setDraft((d) => ({ ...d, [name]: v }));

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

  const body = (
    <>
      {children}
      {fields
        .filter((f) => !f.optional)
        .map((f) => (
          <FieldInput
            key={f.name}
            spec={f}
            value={draft[f.name]}
            error={errors[f.name]}
            disabled={disabled}
            onChange={(v) => set(f.name, v)}
          />
        ))}
      {fields.some((f) => f.optional) && (
        <OptionalFields>
          {fields
            .filter((f) => f.optional)
            .map((f) => (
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
      )}
    </>
  );
  const save = (
    <Button type="submit" loading={pending}>
      {saveLabel ?? t("common.save")}
    </Button>
  );
  return dialog ? (
    <form onSubmit={submit}>
      <DialogPanel className="flex flex-col gap-4">{body}</DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
        {!disabled && save}
      </DialogFooter>
    </form>
  ) : (
    <form className="flex flex-col gap-4" onSubmit={submit}>
      {body}
      {!disabled && <div>{save}</div>}
    </form>
  );
}

function FieldInput({
  spec: f,
  value,
  error,
  disabled,
  onChange,
}: {
  spec: FieldSpec;
  value: string | boolean | undefined;
  error?: string;
  disabled?: boolean;
  onChange: (v: string | boolean) => void;
}) {
  const id = useId();
  const help = f.help && <FieldDescription>{f.help}</FieldDescription>;
  const err = error && (
    <p id={`${id}-err`} role="alert" className="text-destructive-foreground text-xs">
      {error}
    </p>
  );
  if (f.kind === "bool")
    return (
      <Field className="flex-row items-start gap-3">
        <Switch
          id={id}
          aria-label={f.label}
          checked={value === true}
          disabled={disabled}
          onCheckedChange={(c) => onChange(c)}
        />
        <div className="flex flex-col gap-1">
          <FieldLabel htmlFor={id}>{f.label}</FieldLabel>
          {help}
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
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {(f.options ?? []).map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
        {help}
        {err}
      </Field>
    );
  const text = typeof value === "string" ? value : "";
  return (
    <Field>
      <FieldLabel>{f.label}</FieldLabel>
      {f.kind === "lines" || f.kind === "json" || f.kind === "textarea" ? (
        <Textarea
          value={text}
          rows={f.kind === "json" ? 6 : 3}
          className={f.kind === "json" || f.kind === "lines" ? "font-mono" : undefined}
          placeholder={f.placeholder}
          disabled={disabled}
          aria-invalid={!!error || undefined}
          aria-describedby={error ? `${id}-err` : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      ) : (
        <Input
          value={text}
          type={f.kind === "number" ? "number" : f.kind === "secret" ? "password" : "text"}
          autoComplete={f.kind === "secret" ? "new-password" : "off"}
          min={f.min}
          max={f.max}
          step={f.kind === "number" ? (f.step ?? "any") : undefined}
          required={f.required}
          placeholder={f.kind === "secret" ? t("settings.secret_unchanged") : f.placeholder}
          disabled={disabled}
          aria-invalid={!!error || undefined}
          aria-describedby={error ? `${id}-err` : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {help}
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
}: {
  label: string;
  title: string;
  description: string;
  confirmLabel?: string;
  onConfirm: () => void;
  pending?: boolean;
  variant?: "destructive-outline" | "outline" | "destructive" | "default";
  disabled?: boolean;
  ariaLabel?: string;
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <Button
        size="sm"
        variant={variant}
        loading={pending}
        disabled={disabled}
        aria-label={ariaLabel}
        onClick={() => setOpen(true)}
      >
        {label}
      </Button>
      <AlertDialog open={open} onOpenChange={setOpen}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{title}</AlertDialogTitle>
            <AlertDialogDescription>{description}</AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant={variant === "outline" || variant === "default" ? "default" : "destructive"}
              onClick={() => {
                setOpen(false);
                onConfirm();
              }}
            >
              {confirmLabel ?? t("common.confirm")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </>
  );
}

/** A secret shown once (identity secret, webhook signing secret) with a copy button. */
export function ShownOnce({ label, secret }: { label: string; secret: string }) {
  return (
    <div className="flex flex-col gap-2 rounded-lg border border-warning/40 bg-warning/8 p-3">
      <p className="font-medium text-sm">{label}</p>
      <code className="break-all font-mono text-xs">{secret}</code>
      <div>
        <Button
          size="sm"
          variant="outline"
          onClick={() => {
            void navigator.clipboard?.writeText(secret);
            toast.success(t("settings.copied"));
          }}
        >
          {t("settings.copy")}
        </Button>
      </div>
    </div>
  );
}

/** Pretty JSON, read-only. */
export function JsonView({ value, label }: { value: unknown; label: string }) {
  return <CodeBlock label={label} text={JSON.stringify(value, null, 2)} />;
}

/** Read-only code or data, keyboard-scrollable. */
export function CodeBlock({ label, text }: { label: string; text: string }) {
  return (
    <figure aria-label={label}>
      <pre
        className="max-h-96 overflow-auto rounded-lg bg-muted p-3 font-mono text-xs"
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be reachable by keyboard
        tabIndex={0}
      >
        {text}
      </pre>
    </figure>
  );
}
