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
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { showValue } from "@/lib/data";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function PageHeader({
  title,
  description,
  actions,
  children,
}: {
  title: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
  children?: ReactNode;
}) {
  return (
    <header className="flex flex-wrap items-start justify-between gap-4">
      <div className="min-w-0">
        <h1 className="truncate font-semibold text-2xl">{title}</h1>
        {description && <p className="text-muted-foreground text-sm">{description}</p>}
        {children}
      </div>
      {actions && <div className="flex flex-wrap items-center gap-2">{actions}</div>}
    </header>
  );
}

export interface Option {
  value: string;
  label: string;
}

/** A house Select with an accessible name. */
export function Choice({
  label,
  value,
  options,
  onChange,
  className,
}: {
  label: string;
  value: string;
  options: Option[];
  onChange: (value: string) => void;
  className?: string;
}) {
  return (
    <Select items={options} value={value} onValueChange={(v) => onChange(String(v ?? ""))}>
      <SelectTrigger aria-label={label} className={cn("w-auto min-w-32", className)}>
        <SelectValue />
      </SelectTrigger>
      <SelectPopup>
        {options.map((o) => (
          <SelectItem key={o.value} value={o.value}>
            {o.label}
          </SelectItem>
        ))}
      </SelectPopup>
    </Select>
  );
}

/** "Load more" for an infinite query. */
export function LoadMore({
  q,
}: {
  q: { hasNextPage: boolean; isFetchingNextPage: boolean; fetchNextPage: () => unknown };
}) {
  if (!q.hasNextPage) return null;
  return (
    <div className="flex justify-center p-2">
      <Button variant="outline" loading={q.isFetchingNextPage} onClick={() => q.fetchNextPage()}>
        {t("data.load_more")}
      </Button>
    </div>
  );
}

export function JsonView({ value, label }: { value: unknown; label?: string }) {
  return (
    <section aria-label={label}>
      <pre className="max-h-96 overflow-auto rounded-md border bg-muted p-3 font-mono text-xs">
        {JSON.stringify(value, null, 2)}
      </pre>
    </section>
  );
}

/** Properties as a definition list, keys sorted. */
export function PropList({ props, label }: { props: Record<string, unknown>; label: string }) {
  const keys = Object.keys(props).sort();
  if (keys.length === 0) return <p className="text-muted-foreground text-sm">{t("data.none")}</p>;
  return (
    <dl
      aria-label={label}
      className="grid grid-cols-[minmax(8rem,auto)_1fr] gap-x-4 gap-y-1 text-sm"
    >
      {keys.map((k) => (
        <div key={k} className="contents">
          <dt className="truncate font-mono text-muted-foreground">{k}</dt>
          <dd className="break-all font-mono">{showValue(props[k])}</dd>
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
