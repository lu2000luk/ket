// Small controls of the data request form builder: titled blocks, a switch row, a number with its unit, a text in the
// language being edited, and the reorderable row of request types and fields.
import { GripVertical } from "lucide-react";
import { type ReactNode, useState } from "react";
import { Panel } from "@/components/page";
import { type ActionList, ContextMenu } from "@/components/ui/action-menu";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import type { useReorder } from "@/components/widgets/reorder";
import { type Texts, withText } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function Block({
  title,
  bare,
  actions,
  flush,
  children,
}: {
  title: string;
  /** the tab above says the same: the title is for screen readers only */
  bare?: boolean;
  actions?: ReactNode;
  /** rows bring their own padding */
  flush?: boolean;
  children: ReactNode;
}) {
  return (
    <section aria-label={title} className="flex min-w-0 flex-col gap-3">
      {!bare && (
        <div className="flex min-h-7 items-center justify-between gap-2">
          <h2 className="text-section">{title}</h2>
          {actions}
        </div>
      )}
      <Panel className={cn("flex min-w-0 flex-col", flush ? "p-1.5" : "gap-4 p-4")}>
        {children}
      </Panel>
    </section>
  );
}

export function Toggle({
  label,
  hint,
  checked,
  onChange,
}: {
  label: string;
  /** what switching it on means, when that is more than its label says */
  hint?: ReactNode;
  checked: boolean;
  onChange: (on: boolean) => void;
}) {
  return (
    <Field>
      <div className="flex w-full items-center justify-between gap-3">
        <FieldLabel>{label}</FieldLabel>
        <Switch checked={checked} onCheckedChange={onChange} aria-label={label} />
      </div>
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}

/** A whole number in the unit people think in; `scale` turns it into the stored one (hours → 3600 seconds). */
export function Num({
  label,
  value,
  min,
  max,
  unit,
  scale = 1,
  onChange,
}: {
  label: string;
  value: number;
  min: number;
  max: number;
  unit?: string;
  scale?: number;
  onChange: (value: number) => void;
}) {
  const shown = String(Number((value / scale).toFixed(2)));
  const [text, setText] = useState(shown);
  const [seen, setSeen] = useState(shown);
  if (seen !== shown) {
    setSeen(shown);
    if (Number(text) !== Number(shown)) setText(shown);
  }
  const parsed = Math.round(Number(text) * scale);
  const ok = text.trim() !== "" && parsed >= min && parsed <= max;
  const range = t("dsrf.range", { min: Number((min / scale).toFixed(2)), max: max / scale });
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <div className="flex items-center gap-2">
        <Input
          type="number"
          inputMode="decimal"
          step="any"
          className="w-28"
          min={Number((min / scale).toFixed(2))}
          max={max / scale}
          value={text}
          aria-invalid={!ok || undefined}
          title={range}
          onChange={(e) => {
            setText(e.target.value);
            const n = Math.round(Number(e.target.value) * scale);
            if (e.target.value.trim() !== "" && n >= min && n <= max) onChange(n);
          }}
          // what cannot be saved goes back to what is
          onBlur={() => !ok && setText(shown)}
        />
        {unit && <span className="text-body text-muted-foreground">{unit}</span>}
        {!ok && (
          <span role="alert" className="text-destructive-foreground text-meta">
            {range}
          </span>
        )}
      </div>
    </Field>
  );
}

/** One text in the language being edited; empty means the default, shown as the placeholder. */
export function LocaleText({
  label,
  texts,
  locale,
  onChange,
  placeholder,
  rows,
  max = 200,
}: {
  label: string;
  texts: Texts | undefined;
  locale: string;
  onChange: (texts: Texts) => void;
  placeholder?: string;
  rows?: number;
  max?: number;
}) {
  const props = {
    value: texts?.[locale] ?? "",
    maxLength: max,
    placeholder: placeholder ?? (texts && Object.values(texts)[0]),
    lang: locale,
    onChange: (e: { target: { value: string } }) =>
      onChange(withText(texts, locale, e.target.value)),
  };
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      {rows ? <Textarea rows={rows} {...props} /> : <Input {...props} />}
    </Field>
  );
}

/** A row that is dragged by its handle, opens to its settings, and has its actions on right click. */
export function ItemRow({
  reorder,
  index,
  name,
  hint,
  dim,
  end,
  actions,
  defaultOpen,
  children,
}: {
  reorder: ReturnType<typeof useReorder>;
  index: number;
  name: string;
  hint?: ReactNode;
  dim?: boolean;
  end: ReactNode;
  actions: ActionList;
  defaultOpen?: boolean;
  children: ReactNode;
}) {
  return (
    <ContextMenu
      actions={actions}
      render={<li />}
      {...reorder.item(index)}
      className="grid min-w-0 grid-cols-[auto_minmax(0,1fr)_auto] items-start gap-x-1 rounded-lg px-1 py-0.5 hover:bg-muted/60 data-dragging:opacity-50 data-over:bg-brand-subtle"
    >
      <button
        type="button"
        {...reorder.handle(index)}
        aria-label={t("dsrf.move", { name })}
        className="flex h-9 w-6 cursor-grab items-center justify-center rounded-md text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
      >
        <GripVertical className="size-4" aria-hidden />
      </button>
      <Disclosure
        defaultOpen={defaultOpen}
        triggerClassName="min-h-9 rounded-md"
        panelClassName="flex flex-col gap-4 pt-2 pb-4"
        title={
          <span className={cn("flex min-w-0 items-baseline gap-2", dim && "text-muted-foreground")}>
            <span className="truncate font-medium text-body">{name}</span>
            {hint && <span className="shrink-0 text-meta text-muted-foreground">{hint}</span>}
          </span>
        }
      >
        {children}
      </Disclosure>
      <div className="flex min-h-9 items-center pe-1">{end}</div>
    </ContextMenu>
  );
}

/** "Move up" and "Move down" of a list's context menu. */
export function moveActions(
  index: number,
  total: number,
  move: (from: number, to: number) => void,
): ActionList {
  return [
    {
      id: "up",
      label: t("dsrf.up"),
      disabled: index === 0,
      onSelect: () => move(index, index - 1),
    },
    {
      id: "down",
      label: t("dsrf.down"),
      disabled: index === total - 1,
      onSelect: () => move(index, index + 1),
    },
  ];
}
