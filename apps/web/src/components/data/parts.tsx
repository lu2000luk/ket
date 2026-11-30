// Small building blocks of the data pages (#100): page header, a labelled select, "load more", JSON view,
// key/value list and a delete confirmation.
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
import { JsonInspector } from "@/components/ui/json-inspector";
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

export { PageHeader } from "@/components/page";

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

export function JsonView({ value, label }: { value: unknown; label: string }) {
  return <JsonInspector value={value} label={label} />;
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
            {props[k] !== null && typeof props[k] === "object" ? (
              <JsonInspector value={props[k]} label={k} framed={false} />
            ) : (
              showValue(props[k])
            )}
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
