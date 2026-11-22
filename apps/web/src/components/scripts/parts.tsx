// Small building blocks shared by the automation pages (scripts, hooks, jobs, configs, secrets, connectors, git).
import { Link, useRouteContext } from "@tanstack/react-router";
import { type ReactNode, useEffect, useState } from "react";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { formatDateTime, t } from "@/lib/i18n";
import { pretty } from "@/lib/scripts";
import { cn } from "@/lib/utils";

/** The org/project/env (and member) of the current env route. */
export const useScope = () => useRouteContext({ from: "/$org/$project/$env" });

/** `/:org/:project/:env` of the current env route. */
export function useBase() {
  const { org, project, env } = useScope();
  return `/${org.slug}/${project.slug}/${env.slug}`;
}

/** A link below the current env (`to` starts with `/`, e.g. `/scripts/foo`). */
export function EnvLink({
  to,
  children,
  className,
  search,
}: {
  to: string;
  children: ReactNode;
  className?: string;
  search?: Record<string, string>;
}) {
  const base = useBase();
  const qs = search ? `?${new URLSearchParams(search)}` : "";
  return (
    <Link
      to={`${base}${to}${qs}` as "/"}
      className={className ?? "font-medium underline-offset-4 hover:underline"}
    >
      {children}
    </Link>
  );
}

export function PageHeader({
  title,
  description,
  actions,
}: {
  title: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
}) {
  return (
    <header className="flex items-start justify-between gap-4">
      <div className="flex flex-col gap-1">
        <h1 className="font-semibold text-2xl">{title}</h1>
        {description && <p className="text-muted-foreground text-sm">{description}</p>}
      </div>
      {actions && <div className="flex shrink-0 items-center gap-2">{actions}</div>}
    </header>
  );
}

export function Page({ children, className }: { children: ReactNode; className?: string }) {
  return <div className={cn("flex flex-col gap-6 p-6", className)}>{children}</div>;
}

const TONE: Record<string, "success" | "error" | "warning" | "info" | "secondary" | "outline"> = {
  ok: "success",
  ready: "success",
  active: "success",
  applied: "success",
  closed: "success",
  building: "info",
  pending: "warning",
  paused: "warning",
  canary: "info",
  half_open: "warning",
  untested: "secondary",
  superseded: "secondary",
  rejected: "error",
  failed: "error",
  error: "error",
  failing: "error",
  open: "error",
  timeout: "error",
  killed: "error",
  rolled_back: "warning",
  quarantined: "error",
};

/** A status word as a colored badge. */
export function StatusBadge({ status }: { status?: string | null }) {
  if (!status) return null;
  return <Badge variant={TONE[status] ?? "outline"}>{status.replace(/_/g, " ")}</Badge>;
}

export function Json({ value, className }: { value: unknown; className?: string }) {
  return (
    <pre
      className={cn(
        "max-h-80 overflow-auto rounded-md border bg-muted p-3 font-mono text-xs",
        className,
      )}
    >
      {pretty(value)}
    </pre>
  );
}

export const When = ({ at }: { at?: string | null }) =>
  at ? <time dateTime={at}>{formatDateTime(at)}</time> : <span>—</span>;

export interface Choice {
  value: string;
  label: string;
}

/** A labelled coss Select over plain string values. */
export function ChoiceField({
  label,
  value,
  onChange,
  choices,
  description,
  className,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  choices: Choice[];
  description?: string;
  className?: string;
}) {
  return (
    <Field className={className}>
      <FieldLabel>{label}</FieldLabel>
      <Select items={choices} value={value} onValueChange={(v) => onChange(String(v ?? ""))}>
        <SelectTrigger aria-label={label}>
          <SelectValue />
        </SelectTrigger>
        <SelectPopup>
          {choices.map((c) => (
            <SelectItem key={c.value} value={c.value}>
              {c.label}
            </SelectItem>
          ))}
        </SelectPopup>
      </Select>
      {description && <FieldDescription>{description}</FieldDescription>}
    </Field>
  );
}

/** A JSON textarea with its parse error. */
export function JsonField({
  label,
  value,
  onChange,
  error,
  rows = 6,
  description,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  error?: string | null;
  rows?: number;
  description?: string;
}) {
  return (
    <Field className="w-full">
      <FieldLabel>{label}</FieldLabel>
      <Textarea
        className="w-full font-mono text-xs"
        rows={rows}
        value={value}
        onChange={(e) => onChange(e.target.value)}
        spellCheck={false}
      />
      {description && <FieldDescription>{description}</FieldDescription>}
      {error && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {error}
        </p>
      )}
    </Field>
  );
}

/** Parses JSON text: `{ok, value}` or `{ok: false, error}`; empty text is `fallback`. */
export function parseJson(
  text: string,
  fallback: unknown = undefined,
): { ok: true; value: unknown } | { ok: false; error: string } {
  if (!text.trim()) return { ok: true, value: fallback };
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : String(e) };
  }
}

/**
 * Confirmation for an action that changes what runs in an environment (promote, roll back): names the env, and
 * in production needs the "I understand" checkbox, as the deploy dialog does. Cannot be dismissed while pending.
 */
export function ConfirmDialog({
  open,
  onOpenChange,
  title,
  body,
  confirm,
  production,
  pending,
  onConfirm,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  body: string;
  confirm: string;
  production: boolean;
  pending: boolean;
  onConfirm: () => void;
}) {
  const [ok, setOk] = useState(false);
  useEffect(() => {
    if (open) setOk(false);
  }, [open]);
  return (
    <AlertDialog open={open} onOpenChange={(o) => (o || !pending) && onOpenChange(o)}>
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle className="break-words">{title}</AlertDialogTitle>
          <AlertDialogDescription className="break-words">{body}</AlertDialogDescription>
        </AlertDialogHeader>
        {production && (
          // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
          <label className="mx-6 mb-4 flex cursor-pointer items-center gap-2 text-sm">
            <Checkbox checked={ok} onCheckedChange={(v) => setOk(v === true)} />
            {t("deploy.confirm_production")}
          </label>
        )}
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" disabled={pending} />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant={production ? "destructive" : "default"}
            disabled={production && !ok}
            loading={pending}
            onClick={onConfirm}
          >
            {confirm}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}
