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
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";
import { Tip } from "@/components/ui/tooltip";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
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

export { Page, PageHeader } from "@/components/page";
export { StatusBadge } from "@/components/status-badge";

/** `capabilities("all")` (R-26): a manifest or `granted_caps` of `{all: true}`. */
export const allCaps = (caps: unknown): boolean =>
  typeof caps === "object" && caps !== null && (caps as { all?: unknown }).all === true;

/** The "all capabilities" tag of a script whose deployment or version holds `{all: true}`; nothing otherwise. */
export function AllCapsBadge({ caps }: { caps: unknown }) {
  if (!allCaps(caps)) return null;
  return (
    <Tip label={t("scripts.all_caps_title")}>
      <Badge variant="warning">{t("scripts.all_caps")}</Badge>
    </Tip>
  );
}

/** A capability diff as the deploy reads it: `+ kv: write, + all capabilities (current and future)`. */
export const capDiff = (caps: readonly string[] | null | undefined, sign: "+" | "-" = "+") =>
  (caps ?? []).map((c) => `${sign} ${c}`).join(", ");

export function Json({ value, className }: { value: unknown; className?: string }) {
  return (
    <pre
      className={cn(
        "max-h-80 overflow-auto rounded-xl border bg-card p-3 font-mono text-mono",
        className,
      )}
    >
      {pretty(value)}
    </pre>
  );
}

export const When = ({ at }: { at?: string | null }) =>
  at ? <time dateTime={at}>{formatDateTime(at)}</time> : <span>—</span>;

/** A relative time for lists ("3 hours ago"), the absolute time on hover (DESIGN.md checklist 24). */
export const Ago = ({ at, className }: { at?: string | null; className?: string }) =>
  at ? (
    <time dateTime={at} title={formatDateTime(at)} className={cn("whitespace-nowrap", className)}>
      {formatAgo(at)}
    </time>
  ) : (
    <span className="text-muted-foreground">—</span>
  );

/** An id, key or hash in mono 12, truncated with the full value on hover. */
export function Mono({ children, className }: { children?: ReactNode; className?: string }) {
  if (children === undefined || children === null || children === "")
    return <span className="text-muted-foreground">—</span>;
  return (
    <code
      title={typeof children === "string" ? children : undefined}
      className={cn("min-w-0 truncate font-mono text-mono", className)}
    >
      {children}
    </code>
  );
}

/** The facts sidebar of a detail page (DESIGN.md "Lists → detail"): label above value, hairline separated. */
export function Facts({ children, className }: { children: ReactNode; className?: string }) {
  return <dl className={cn("flex min-w-0 flex-col divide-y", className)}>{children}</dl>;
}

export function Fact({ label, children }: { label: ReactNode; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-1 px-4 py-3">
      <dt className="text-meta text-muted-foreground">{label}</dt>
      <dd className="min-w-0 break-words text-body">{children}</dd>
    </div>
  );
}

export interface LogLine {
  key: string;
  level?: string | null;
  message?: string | null;
  /** an ISO time, shown as a clock time with the full time on hover */
  ts?: string | null;
  /** a trailing muted detail (an invocation id) */
  meta?: ReactNode;
}

const LEVEL: Record<string, string> = {
  debug: "text-muted-foreground",
  info: "text-info-foreground",
  warn: "text-warning-foreground",
  warning: "text-warning-foreground",
  error: "text-destructive-foreground",
};

const clock = (iso: string) =>
  new Date(iso).toLocaleTimeString(undefined, {
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  });

/** Logs in mono 12 with line numbers and level colors (DESIGN.md "Code and logs"); the level is also text. */
export function LogLines({
  lines,
  label,
  className,
}: {
  lines: LogLine[];
  label: string;
  className?: string;
}) {
  return (
    <div
      role="log"
      aria-label={label}
      // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable box must be keyboard scrollable
      tabIndex={0}
      className={cn(
        "min-w-0 overflow-auto rounded-xl border bg-card py-1 font-mono text-mono outline-none focus-visible:ring-2 focus-visible:ring-ring",
        className,
      )}
    >
      <ol className="min-w-max">
        {lines.map((l, i) => (
          <li
            key={l.key}
            className="grid grid-cols-[2.5rem_auto_3.25rem_minmax(0,1fr)] items-baseline gap-x-3 px-2 hover:bg-muted"
          >
            <span aria-hidden className="select-none text-end text-gray-600 tabular-nums">
              {i + 1}
            </span>
            {l.ts ? (
              <time
                dateTime={l.ts}
                title={formatDateTime(l.ts)}
                className="text-muted-foreground tabular-nums"
              >
                {clock(l.ts)}
              </time>
            ) : (
              <span />
            )}
            <span className={cn("uppercase", LEVEL[String(l.level ?? "info")] ?? "")}>
              {String(l.level ?? "info").slice(0, 5)}
            </span>
            <span className="whitespace-pre-wrap break-all">
              {l.message}
              {l.meta && <span className="ms-2 text-muted-foreground">{l.meta}</span>}
            </span>
          </li>
        ))}
      </ol>
    </div>
  );
}

export interface Choice {
  value: string;
  label: string;
  /** a leading icon or logo (DESIGN.md "Selects") */
  icon?: ReactNode;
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
          {choices.some((c) => c.icon) ? <SelectIconValue items={choices} /> : <SelectValue />}
        </SelectTrigger>
        <SelectPopup>
          {choices.map((c) => (
            <SelectItem key={c.value} value={c.value} icon={c.icon}>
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
