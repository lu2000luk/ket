// Sheet / drawer (DESIGN.md "Lists → detail", "Drawers", motion rules): a Base UI dialog pinned to one edge. It slides
// from its own edge on the gentle spring (which never overshoots: no gap opens at the edge), Esc and the backdrop close it. Right
// drawers are 480 (quick look), 560 (entity edit) or 720 (JSON, diff) wide, never closer than 48 to the left edge;
// the header is sticky and can carry prev/next (j/k) for stepping through the list it was opened from.
import { Dialog as DialogPrimitive } from "@base-ui/react/dialog";
import { ChevronDown, ChevronUp, XIcon } from "lucide-react";
import type React from "react";
import { useEffect } from "react";
import { Button } from "@/components/ui/button";
import { DialogBackdrop } from "@/components/ui/dialog";
import { useReturnFocus } from "@/components/ui/return-focus";
import { cn } from "@/lib/utils";

export const Sheet: typeof DialogPrimitive.Root = DialogPrimitive.Root;
export const SheetTrigger: typeof DialogPrimitive.Trigger = DialogPrimitive.Trigger;
export const SheetClose: typeof DialogPrimitive.Close = DialogPrimitive.Close;

const SIDE = {
  right:
    "inset-y-0 end-0 h-dvh w-[min(calc(100vw-48px),var(--sheet-w,480px))] border-s data-starting-style:translate-x-full data-ending-style:translate-x-full rtl:data-starting-style:-translate-x-full rtl:data-ending-style:-translate-x-full",
  left: "inset-y-0 start-0 h-dvh w-[min(100vw,var(--sheet-w,var(--sidebar-w)))] border-e data-starting-style:-translate-x-full data-ending-style:-translate-x-full rtl:data-starting-style:translate-x-full rtl:data-ending-style:translate-x-full",
  bottom:
    "inset-x-0 bottom-0 max-h-[85dvh] rounded-t-3xl border-t data-starting-style:translate-y-full data-ending-style:translate-y-full",
} as const;

export function SheetPopup({
  side = "right",
  className,
  children,
  showCloseButton = true,
  size,
  ...props
}: DialogPrimitive.Popup.Props & {
  side?: keyof typeof SIDE;
  /** right/left drawers: sm 480, md 560, lg 720 (a `--sheet-w` style still wins) */
  size?: "sm" | "md" | "lg";
  showCloseButton?: boolean;
}): React.ReactElement {
  const { mark, ...focus } = useReturnFocus();
  return (
    <DialogPrimitive.Portal>
      <DialogBackdrop />
      <DialogPrimitive.Popup
        data-slot="sheet-popup"
        data-side={side}
        className={cn(
          "fixed z-50 flex flex-col border-popover-border bg-popover text-popover-foreground outline-none",
          "transition-[translate] spring-gentle data-ending-style:duration-(--duration-snappy) data-ending-style:ease-out",
          // opened or closed by a key: there at once. Duration, not `transition-none`, so a slide under way finishes
          "in-data-[input=key]:duration-0!",
          SIDE[side],
          size && { sm: "[--sheet-w:480px]", md: "[--sheet-w:560px]", lg: "[--sheet-w:720px]" }[size],
          className,
        )}
        {...focus}
        {...props}
      >
        {mark}
        {children}
        {showCloseButton && (
          <DialogPrimitive.Close
            aria-label="Close"
            className="absolute end-3 top-2.5 z-20"
            render={<Button size="icon-sm" variant="ghost" shortcut="Esc" />}
          >
            <XIcon />
          </DialogPrimitive.Close>
        )}
      </DialogPrimitive.Popup>
    </DialogPrimitive.Portal>
  );
}

/** Sticky 48+ header. `onPrev`/`onNext` add up/down buttons and the j/k keys (ignored while typing). */
export function SheetHeader({
  className,
  children,
  onPrev,
  onNext,
  ...props
}: React.ComponentProps<"div"> & { onPrev?: () => void; onNext?: () => void }) {
  useEffect(() => {
    if (!onPrev && !onNext) return;
    const onKey = (e: KeyboardEvent) => {
      const el = e.target as HTMLElement | null;
      if (e.metaKey || e.ctrlKey || e.altKey || el?.closest("input, textarea, select, [contenteditable]"))
        return;
      if (e.key === "j") onNext?.();
      else if (e.key === "k") onPrev?.();
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [onPrev, onNext]);
  const nav = onPrev || onNext;
  return (
    <div
      data-slot="sheet-header"
      className={cn(
        "sticky top-0 z-10 flex min-h-12 items-center gap-2 border-b bg-popover px-4 py-2.5 pe-12",
        className,
      )}
      {...props}
    >
      <div className="flex min-w-0 flex-1 flex-col gap-0.5">{children}</div>
      {nav && (
        <div className="flex shrink-0 items-center">
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label="Previous"
            shortcut="K"
            aria-keyshortcuts="k"
            disabled={!onPrev}
            onClick={onPrev}
          >
            <ChevronUp aria-hidden />
          </Button>
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label="Next"
            shortcut="J"
            aria-keyshortcuts="j"
            disabled={!onNext}
            onClick={onNext}
          >
            <ChevronDown aria-hidden />
          </Button>
        </div>
      )}
    </div>
  );
}

export function SheetTitle({ className, ...props }: DialogPrimitive.Title.Props) {
  return (
    <DialogPrimitive.Title
      data-slot="sheet-title"
      className={cn("min-w-0 break-words text-section", className)}
      {...props}
    />
  );
}

export function SheetDescription({ className, ...props }: DialogPrimitive.Description.Props) {
  return (
    <DialogPrimitive.Description
      data-slot="sheet-description"
      className={cn("text-meta text-muted-foreground", className)}
      {...props}
    />
  );
}

export function SheetBody({ className, ...props }: React.ComponentProps<"div">) {
  return (
    <div
      data-slot="sheet-body"
      className={cn("min-h-0 flex-1 overflow-auto p-4", className)}
      {...props}
    />
  );
}

export function SheetFooter({ className, ...props }: React.ComponentProps<"div">) {
  return (
    <div
      data-slot="sheet-footer"
      className={cn("flex items-center justify-end gap-2 border-t px-4 py-3", className)}
      {...props}
    />
  );
}
