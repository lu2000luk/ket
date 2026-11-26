// DESIGN.md "Opinionated forms": a rarely used field exists but stays hidden until it is set. Closed, it is a small
// "+ <label>" chip; opening it reveals the field (focused) above the chips. The field stays mounted while hidden
// (`hidden`), so uncontrolled inputs keep their default values in FormData.
import { Plus } from "lucide-react";
import { type ReactNode, useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function OptionalField({
  label,
  set = false,
  onOpen,
  children,
}: {
  label: string;
  /** The field has a value (or needs one, e.g. it is invalid): show it. Never hides an opened field again. */
  set?: boolean;
  /** Runs when the chip is clicked. A boolean option sets itself here, so the chip click is the change. */
  onOpen?: () => void;
  children: ReactNode;
}) {
  const [open, setOpen] = useState(set);
  const [focus, setFocus] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (set) setOpen(true);
  }, [set]);
  useEffect(() => {
    if (open && focus) {
      ref.current
        ?.querySelector<HTMLElement>("input:not([type=hidden]),textarea,button,[tabindex]")
        ?.focus();
      setFocus(false);
    }
  }, [open, focus]);
  return (
    <>
      {!open && (
        <Button
          type="button"
          variant="outline"
          size="xs"
          className="rounded-full text-muted-foreground hover:text-foreground"
          aria-label={t("common.add_field", { label })}
          onClick={() => {
            onOpen?.();
            setFocus(true);
            setOpen(true);
          }}
        >
          <Plus aria-hidden />
          {label}
        </Button>
      )}
      <div
        ref={ref}
        hidden={!open}
        className="order-first flex w-full basis-full flex-col gap-4 pb-2"
      >
        {children}
      </div>
    </>
  );
}

/** Groups `OptionalField`s: opened fields stack on top, the remaining chips wrap in one row below. */
export function OptionalFields({
  className,
  children,
}: {
  className?: string;
  children: ReactNode;
}) {
  return (
    <div className={cn("flex w-full flex-wrap items-center gap-x-1.5 gap-y-2", className)}>
      {children}
    </div>
  );
}
