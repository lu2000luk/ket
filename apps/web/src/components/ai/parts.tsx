// Shared parts of the AI proxy configuration pages (04 §18.2): hub tabs, the entity sheet, form fields for lists,
// JSON, numbers and KEX, the provider/model picker with variants and the delete confirmation.
import { useRouteContext } from "@tanstack/react-router";
import { ArrowDown, ArrowUp, Plus, X } from "lucide-react";
import { type ReactNode, useId, useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import { ErrorFix } from "@/components/error-fix";
import { Choice } from "@/components/flags/choice";
import type { PageTab } from "@/components/page";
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import {
  kexPosition,
  type Provider,
  parseJson,
  parseLines,
  splitVariant,
  VARIANTS,
} from "@/lib/ai";
import { ApiError, useOpQuery } from "@/lib/api";
import { parseIds } from "@/lib/flags";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const useEnvScope = () => useRouteContext({ from: "/$org/$project/$env" });

/** The env path prefix `/:org/:project/:env/ai`. */
export function useAiBase() {
  const { org, project, env } = useEnvScope();
  return `/${org.slug}/${project.slug}/${env.slug}/ai`;
}

/** Tabs of the two AI hubs: models (aliases, catalog, presets) and access (keys, budgets and limits). */
export function useHubTabs(hub: "models" | "access"): PageTab[] {
  const base = useAiBase();
  return hub === "models"
    ? [
        { label: t("ai.tab_aliases"), href: `${base}/models` },
        { label: t("ai.tab_catalog"), href: `${base}/catalog` },
        { label: t("ai.tab_presets"), href: `${base}/presets` },
      ]
    : [
        { label: t("ai.tab_keys"), href: `${base}/keys` },
        { label: t("ai.tab_budgets"), href: `${base}/budgets` },
      ];
}

/** The providers of this environment (the effective set), for pickers and names. */
export function useProviders() {
  const { org, project, env } = useEnvScope();
  return useOpQuery<{ providers: Provider[] }>("ai_providers.list", {
    org_id: org.id,
    project_id: project.id,
    env_id: env.id,
    limit: 200,
  });
}

/** The error of a failed save, with the KEX position when the server gave one. */
export function SaveError({ error }: { error: unknown }) {
  if (!error) return null;
  const pos = error instanceof ApiError ? kexPosition(error.details) : null;
  return (
    <span className="flex gap-1.5 text-sm">
      {pos && <span className="shrink-0 font-mono text-destructive-foreground">{pos}</span>}
      <ErrorFix error={error} className="text-sm" />
    </span>
  );
}

/** A right-hand sheet holding one entity's form (DESIGN.md: a sheet for entities with more than 3 fields). */
export function SheetForm({
  open,
  onOpenChange,
  title,
  description,
  children,
  submitLabel,
  onSubmit,
  pending,
  disabled,
  error,
  extra,
  wide,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  title: ReactNode;
  description?: ReactNode;
  children: ReactNode;
  submitLabel: string;
  onSubmit?: () => void;
  pending?: boolean;
  disabled?: boolean;
  error?: unknown;
  /** footer content on the left (delete, test) */
  extra?: ReactNode;
  wide?: boolean;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup
        side="right"
        style={{ "--sheet-w": wide ? "44rem" : "32rem" } as React.CSSProperties}
      >
        <form
          className="flex min-h-0 flex-1 flex-col"
          onSubmit={(e) => {
            e.preventDefault();
            if (!disabled) onSubmit?.();
          }}
        >
          <SheetHeader>
            <SheetTitle>{title}</SheetTitle>
            {description && <SheetDescription>{description}</SheetDescription>}
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            {children}
            <SaveError error={error} />
          </SheetBody>
          <SheetFooter>
            {extra && <div className="me-auto flex items-center gap-2">{extra}</div>}
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.cancel")}
            </Button>
            {onSubmit && (
              <Button type="submit" disabled={disabled} loading={pending}>
                {submitLabel}
              </Button>
            )}
          </SheetFooter>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

/** A titled group of fields inside a sheet or form panel. */
export function FieldGroup({
  title,
  description,
  children,
  className,
}: {
  title: ReactNode;
  description?: ReactNode;
  children: ReactNode;
  className?: string;
}) {
  const id = useId();
  return (
    <fieldset aria-labelledby={id} className={cn("flex min-w-0 flex-col gap-4", className)}>
      <div className="flex flex-col gap-0.5">
        <legend id={id} className="text-section">
          {title}
        </legend>
        {description && <p className="text-meta text-muted-foreground">{description}</p>}
      </div>
      {children}
    </fieldset>
  );
}

export function TextField({
  label,
  value,
  onChange,
  hint,
  optional,
  mono,
  placeholder,
  type,
  invalid,
  autoFocus,
  disabled,
  className,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  optional?: boolean;
  mono?: boolean;
  placeholder?: string;
  type?: string;
  invalid?: boolean;
  autoFocus?: boolean;
  disabled?: boolean;
  className?: string;
}) {
  return (
    <Field className={cn("w-full", className)}>
      <FieldLabel>
        {label}
        {optional && <span className="font-normal text-muted-foreground">{t("ai.optional")}</span>}
      </FieldLabel>
      <Input
        value={value}
        type={type}
        inputMode={type === "number" ? "numeric" : undefined}
        // keeps browsers from offering to save a provider API key as a login
        autoComplete={type === "password" ? "new-password" : undefined}
        placeholder={placeholder}
        className={cn(mono && "font-mono")}
        aria-invalid={invalid || undefined}
        autoFocus={autoFocus}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value)}
      />
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}

/** One value per line (or comma separated unless `lines`, as regex patterns need): allowlists, patterns, hosts. */
export function ListField({
  label,
  value,
  onChange,
  hint,
  rows = 3,
  placeholder,
  lines = false,
  disabled,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  rows?: number;
  placeholder?: string;
  lines?: boolean;
  disabled?: boolean;
}) {
  const n = (lines ? parseLines(value) : parseIds(value)).length;
  return (
    <Field className="w-full">
      <FieldLabel>
        {label}
        <span className="font-normal text-muted-foreground tabular-nums">
          {n > 0 ? `· ${n}` : t("ai.optional")}
        </span>
      </FieldLabel>
      <Textarea
        rows={rows}
        className="font-mono"
        placeholder={placeholder}
        value={value}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value)}
      />
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}

/** Several model names (aliases or `<provider>/<model>`), one ModelCombobox each; blank rows are the caller's to drop. */
export function ModelListField({
  label,
  value,
  onChange,
  hint,
  placeholder,
}: {
  label: string;
  value: string[];
  onChange: (v: string[]) => void;
  hint?: ReactNode;
  placeholder?: string;
}) {
  const rows = value.length ? value : [""];
  const n = rows.filter((r) => r.trim() !== "").length;
  return (
    <div className="flex w-full min-w-0 flex-col gap-2">
      <span className="inline-flex items-center gap-2 font-medium text-muted-foreground text-sm/4">
        {label}
        <span className="font-normal text-muted-foreground tabular-nums">
          {n > 0 ? `· ${n}` : t("ai.optional")}
        </span>
      </span>
      {rows.map((r, i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional and edited in place
        <div key={i} className="flex min-w-0 items-center gap-2">
          <ModelCombobox
            label={`${label} ${i + 1}`}
            value={r}
            placeholder={i === 0 ? placeholder : undefined}
            onChange={(v) => onChange(rows.map((x, j) => (j === i ? v : x)))}
          />
          {rows.length > 1 && (
            <Button
              type="button"
              variant="ghost"
              size="icon-sm"
              aria-label={t("ai.remove_model_n", { n: i + 1 })}
              onClick={() => onChange(rows.filter((_, j) => j !== i))}
            >
              <X aria-hidden />
            </Button>
          )}
        </div>
      ))}
      <Button
        type="button"
        variant="ghost"
        size="sm"
        className="self-start"
        onClick={() => onChange([...rows, ""])}
      >
        <Plus aria-hidden />
        {t("ai.model_add")}
      </Button>
      {hint && <p className="text-muted-foreground text-xs">{hint}</p>}
    </div>
  );
}

/** A JSON object field, checked as it is typed. */
export function JsonField({
  label,
  value,
  onChange,
  hint,
  rows = 5,
  optional = true,
  disabled,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  rows?: number;
  optional?: boolean;
  disabled?: boolean;
}) {
  const parsed = parseJson(value);
  return (
    <Field className="w-full" invalid={!parsed.ok}>
      <FieldLabel>
        {label}
        {optional && <span className="font-normal text-muted-foreground">{t("ai.optional")}</span>}
      </FieldLabel>
      <Textarea
        rows={rows}
        spellCheck={false}
        className="font-mono text-xs"
        placeholder="{}"
        aria-invalid={!parsed.ok || undefined}
        value={value}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value)}
      />
      {!parsed.ok ? (
        <p className="text-destructive-foreground text-xs">
          {t("ai.json_invalid", { error: parsed.error })}
        </p>
      ) : (
        hint && <FieldDescription>{hint}</FieldDescription>
      )}
    </Field>
  );
}

/** A multi-line KEX expression; errors come back from the save Op with line and column. */
export function KexField({
  label,
  value,
  onChange,
  hint,
  error,
  vars,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  error?: unknown;
  /** variable names the expression may use, shown under the field */
  vars?: string[];
}) {
  const pos = error instanceof ApiError ? kexPosition(error.details) : null;
  return (
    <Field className="w-full" invalid={!!pos}>
      <FieldLabel>{label}</FieldLabel>
      <Textarea
        rows={3}
        spellCheck={false}
        className="font-mono text-xs"
        aria-invalid={pos ? true : undefined}
        value={value}
        onChange={(e) => onChange(e.target.value)}
      />
      {pos ? (
        <p className="text-destructive-foreground text-xs">
          <span className="me-1 font-mono">{pos}</span>
          {errorMessage(error)}
        </p>
      ) : (
        hint && <FieldDescription>{hint}</FieldDescription>
      )}
      {vars && (
        <div className="flex flex-wrap gap-1">
          {vars.map((v) => (
            <button
              key={v}
              type="button"
              className="rounded-sm border px-1 font-mono text-micro text-muted-foreground outline-none hover:bg-accent hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
              onClick={() => onChange(value ? `${value} ${v}` : v)}
            >
              {v}
            </button>
          ))}
        </div>
      )}
    </Field>
  );
}

/** A switch with its label and a one-line description, for settings lists. */
export function ToggleRow({
  label,
  description,
  checked,
  onChange,
  disabled,
}: {
  label: string;
  description?: ReactNode;
  checked: boolean;
  onChange: (v: boolean) => void;
  disabled?: boolean;
}) {
  const id = useId();
  return (
    <div className="flex items-start justify-between gap-4">
      <div className="flex min-w-0 flex-col gap-0.5">
        <label htmlFor={id} className="font-medium text-sm">
          {label}
        </label>
        {description && <p className="text-meta text-muted-foreground">{description}</p>}
      </div>
      <Switch id={id} checked={checked} onCheckedChange={onChange} disabled={disabled} />
    </div>
  );
}

/** A labelled select over `[value, label]` pairs, with the label above (form layout). */
export function SelectField<T extends string>({
  label,
  value,
  options,
  onChange,
  hint,
  disabled,
  iconOf,
}: {
  label: string;
  value: T;
  options: [T, string][];
  onChange: (v: T) => void;
  hint?: ReactNode;
  disabled?: boolean;
  iconOf?: (v: T) => ReactNode;
}) {
  return (
    <div className="flex w-full flex-col items-start gap-2">
      <span className="font-medium text-sm">{label}</span>
      <Choice
        label={label}
        value={value}
        options={options}
        onChange={onChange}
        disabled={disabled}
        iconOf={iconOf}
        className="w-full"
      />
      {hint && <p className="text-muted-foreground text-xs">{hint}</p>}
    </div>
  );
}

/**
 * A labelled model name with catalog suggestions (`ModelCombobox`): an alias or `<provider>/<model>`, or with
 * `providerId` that provider's upstream id.
 */
export function ModelTextField({
  label,
  value,
  onChange,
  hint,
  optional,
  placeholder,
  providerId,
  invalid,
  disabled,
  className,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  optional?: boolean;
  placeholder?: string;
  providerId?: string | null;
  invalid?: boolean;
  disabled?: boolean;
  className?: string;
}) {
  return (
    <div className={cn("flex w-full min-w-0 flex-col gap-2", className)}>
      <span className="inline-flex items-center gap-2 font-medium text-muted-foreground text-sm/4">
        {label}
        {optional && <span className="font-normal text-muted-foreground">{t("ai.optional")}</span>}
      </span>
      <ModelCombobox
        label={label}
        value={value}
        onChange={onChange}
        placeholder={placeholder}
        providerId={providerId}
        invalid={invalid}
        disabled={disabled}
      />
      {hint && <p className="text-muted-foreground text-xs">{hint}</p>}
    </div>
  );
}

/** A model name with an optional variant suffix (04 §25.1): `openrouter/gpt-4o:nitro`, `smart:free`. */
export function ModelField({
  label,
  value,
  onChange,
  hint,
  optional,
  onNewAlias,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  hint?: ReactNode;
  optional?: boolean;
  /** "New alias" in place: the caller opens the alias sheet and puts the new slug in */
  onNewAlias?: () => void;
}) {
  const [model, variant] = splitVariant(value);
  const join = (m: string, v: string) => (v ? `${m}:${v}` : m);
  return (
    <div className="flex w-full flex-col gap-2">
      <div className="flex w-full items-end gap-2">
        <ModelTextField
          label={label}
          optional={optional}
          value={model}
          onChange={(m) => onChange(join(m, variant))}
        />
        <Choice
          label={t("ai.variant")}
          className="w-36 shrink-0"
          value={variant || "none"}
          options={[
            ["none", t("ai.variant_none")],
            ...VARIANTS.map((v): [string, string] => [v, `:${v}`]),
          ]}
          onChange={(v) => onChange(join(model, v === "none" ? "" : v))}
        />
      </div>
      {(hint || onNewAlias) && (
        <div className="flex items-start justify-between gap-2">
          {hint && <p className="text-muted-foreground text-xs">{hint}</p>}
          {onNewAlias && (
            <Button
              type="button"
              size="xs"
              variant="ghost"
              className="ms-auto shrink-0"
              onClick={onNewAlias}
            >
              <Plus aria-hidden />
              {t("ai.alias_new")}
            </Button>
          )}
        </div>
      )}
    </div>
  );
}

/** Up/down buttons for keyboard reordering of a row (drag also works where the list supports it). */
export function MoveButtons({
  name,
  first,
  last,
  onMove,
  disabled,
}: {
  name: string;
  first: boolean;
  last: boolean;
  onMove: (by: -1 | 1) => void;
  disabled?: boolean;
}) {
  return (
    <div className="flex">
      <Button
        size="icon-xs"
        variant="ghost"
        aria-label={t("ai.move_up", { name })}
        disabled={disabled || first}
        onClick={() => onMove(-1)}
      >
        <ArrowUp aria-hidden />
      </Button>
      <Button
        size="icon-xs"
        variant="ghost"
        aria-label={t("ai.move_down", { name })}
        disabled={disabled || last}
        onClick={() => onMove(1)}
      >
        <ArrowDown aria-hidden />
      </Button>
    </div>
  );
}

/**
 * Confirmation for deleting a configuration entity (recreatable, so a plain confirm); `typed` asks for that name
 * first (DESIGN.md: typed confirmation only for irreversible actions such as revoking a key).
 */
export function ConfirmDelete({
  open,
  onOpenChange,
  title,
  description,
  onConfirm,
  pending,
  error,
  confirmLabel = t("ai.delete"),
  typed,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  title: string;
  description: string;
  onConfirm: () => void;
  pending?: boolean;
  error?: unknown;
  confirmLabel?: string;
  typed?: string;
}) {
  const [text, setText] = useState("");
  return (
    <AlertDialog
      open={open}
      onOpenChange={(o) => {
        setText("");
        onOpenChange(o);
      }}
    >
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle>{title}</AlertDialogTitle>
          <AlertDialogDescription>{description}</AlertDialogDescription>
        </AlertDialogHeader>
        {typed && (
          <div className="px-6">
            <TextField
              label={t("ai.type_to_confirm", { name: typed })}
              value={text}
              mono
              onChange={setText}
            />
          </div>
        )}
        {!!error && (
          <div className="px-6">
            <SaveError error={error} />
          </div>
        )}
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant="destructive"
            loading={pending}
            disabled={!!typed && text !== typed}
            onClick={onConfirm}
          >
            {confirmLabel}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}

/** Label/value facts for a detail sidebar or sheet. */
export function Facts({ items }: { items: [string, ReactNode][] }) {
  return (
    <dl className="grid grid-cols-[minmax(0,8rem)_minmax(0,1fr)] gap-x-4 gap-y-2 text-sm">
      {items.map(([k, v]) => (
        <div key={k} className="contents" data-copy-row>
          <dt className="text-muted-foreground">{k}</dt>
          <dd className="min-w-0 break-words">{v ?? "—"}</dd>
        </div>
      ))}
    </dl>
  );
}

/** A mono identifier that truncates with the full value on hover, plus a copy button. */
export function Mono({
  children,
  className,
  copy = true,
}: {
  children: string;
  className?: string;
  copy?: boolean;
}) {
  if (copy)
    return <CopyValue value={children} className={className} textClassName="font-mono text-xs" />;
  return (
    <span className={cn("block truncate font-mono text-xs", className)} title={children}>
      {children}
    </span>
  );
}

/** The label of an enum value through its message key, falling back to the raw value. */
export function enumLabel(prefix: string, v: string): string {
  return t(`${prefix}_${v}` as MessageKey) ?? v;
}
