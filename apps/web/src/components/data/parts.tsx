// Small building blocks of the data pages (#100): page header, a labelled select, "load more", JSON view,
// key/value list and a delete confirmation.

import type { ReactNode } from "react";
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
  Select,
  SelectIconValue,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { showValue } from "@/lib/data";
import { t } from "@/lib/i18n";
import { countryLabel, parseUa, UA_KEYS, uaLine, uaTokens } from "@/lib/ua";
import { cn } from "@/lib/utils";

export { PageHeader } from "@/components/page";

export interface Option {
  value: string;
  label: string;
  /** a leading icon or logo (DESIGN.md "Selects") */
  icon?: ReactNode;
}

/** A house Select with an accessible name. */
export function Choice({
  label,
  value,
  options,
  onChange,
  className,
  size,
}: {
  label: string;
  value: string;
  options: Option[];
  onChange: (value: string) => void;
  className?: string;
  size?: "sm" | "default";
}) {
  return (
    <Select items={options} value={value} onValueChange={(v) => onChange(String(v ?? ""))}>
      <SelectTrigger aria-label={label} size={size} className={cn("w-auto min-w-32", className)}>
        {options.some((o) => o.icon) ? <SelectIconValue items={options} /> : <SelectValue />}
      </SelectTrigger>
      <SelectPopup>
        {options.map((o) => (
          <SelectItem key={o.value} value={o.value} icon={o.icon}>
            {o.label}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}

/** "Load more" for an infinite query (under a table: small, centered). */
export function LoadMore({
  q,
}: {
  q: { hasNextPage: boolean; isFetchingNextPage: boolean; fetchNextPage: () => unknown };
}) {
  if (!q.hasNextPage) return null;
  return (
    <div className="flex justify-center">
      <Button
        size="sm"
        variant="outline"
        loading={q.isFetchingNextPage}
        onClick={() => q.fetchNextPage()}
      >
        {t("data.load_more")}
      </Button>
    </div>
  );
}

export function JsonView({ value, label }: { value: unknown; label?: string }) {
  return (
    <section aria-label={label}>
      <pre className="max-h-96 overflow-auto rounded-lg border bg-muted p-3 font-mono text-mono">
        {JSON.stringify(value, null, 2)}
      </pre>
    </section>
  );
}

/** Properties as key / value rows (mono, hairline separated), keys sorted. */
export function PropList({ props, label }: { props: Record<string, unknown>; label: string }) {
  const keys = Object.keys(props).sort();
  if (keys.length === 0) return <p className="text-meta text-muted-foreground">{t("data.none")}</p>;
  return (
    <dl aria-label={label} className="flex min-w-0 flex-col divide-y text-mono">
      {keys.map((k) => (
        <div key={k} className="flex min-w-0 items-baseline gap-4 py-1.5 first:pt-0 last:pb-0">
          <dt className="w-2/5 shrink-0 truncate font-mono text-muted-foreground" title={k}>
            {k}
          </dt>
          <dd className="min-w-0 flex-1 font-mono [overflow-wrap:anywhere]">
            <PropValue name={k} value={props[k]} />
          </dd>
        </div>
      ))}
    </dl>
  );
}

/** A confirmation dialog for a destructive action. */
export function Confirm({
  open,
  onOpenChange,
  title,
  description,
  action,
  onConfirm,
  loading,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: string;
  action: string;
  onConfirm: () => void;
  loading?: boolean;
}) {
  return (
    <AlertDialog open={open} onOpenChange={onOpenChange}>
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle>{title}</AlertDialogTitle>
          <AlertDialogDescription>{description}</AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button variant="destructive" loading={loading} onClick={onConfirm}>
            {action}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}

/** A property value: a user agent highlighted with its parsed summary, a country code with its flag, an object
 * as compact `key: value` lines; anything else as text. */
// TODO(JsonInspector): objects in the shared JsonInspector (ui2/json) once it is on master
export function PropValue({ name, value }: { name: string; value: unknown }) {
  if (typeof value === "string" && UA_KEYS.has(name)) return <UaValue ua={value} />;
  if (typeof value === "string" && /country/i.test(name) && /^[A-Za-z]{2}$/.test(value))
    return <CountryValue code={value} />;
  if (value && typeof value === "object" && !Array.isArray(value))
    return (
      <span className="flex flex-col">
        {Object.entries(value).map(([k, v]) => (
          <span key={k}>
            <span className="text-muted-foreground">{k}: </span>
            {showValue(v)}
          </span>
        ))}
      </span>
    );
  return <>{showValue(value)}</>;
}

/** A user-agent string: product names, versions and the platform part in token colours, the parse under it. */
export function UaValue({ ua }: { ua: string }) {
  const line = uaLine(parseUa(ua));
  return (
    <span className="flex flex-col gap-1">
      <span>
        {uaTokens(ua).map((tok, i) => (
          <span
            // biome-ignore lint/suspicious/noArrayIndexKey: tokens are positional
            key={i}
            className={cn(
              tok.kind === "product" && "text-foreground",
              tok.kind === "version" && "text-info-foreground",
              (tok.kind === "platform" || tok.kind === "text") && "text-muted-foreground",
            )}
          >
            {tok.text}
          </span>
        ))}
      </span>
      {line && <span className="font-sans text-meta text-foreground">{line}</span>}
    </span>
  );
}

/** A country code as flag and name, the code in the title. */
export function CountryValue({ code, city }: { code: string; city?: string | null }) {
  const c = countryLabel(code);
  return (
    <span title={code.toUpperCase()} className="font-sans">
      {c.flag && <span aria-hidden>{c.flag} </span>}
      {[city, c.name].filter(Boolean).join(", ")}
    </span>
  );
}
