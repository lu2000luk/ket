"use client";

import { Tooltip as TooltipPrimitive } from "@base-ui/react/tooltip";
import type React from "react";
import { createContext, type ReactElement, type ReactNode, useContext } from "react";
import { actionOf, shortcutText } from "@/lib/actions";
import { cn } from "@/lib/utils";

/**
 * Tooltip delay by importance (DESIGN.md "Tooltips"): about 500 ms in content, 200 ms on always-visible chrome
 * (sidebar, top bar, toolbars) where people need the name right away. Inside the root `TooltipProvider` a tooltip
 * that opens while another is open, or within 300 ms of one closing, opens instantly (the delay group).
 */
export const TIP_DELAY = { content: 500, chrome: 200, group: 300 } as const;

const TipDelay = createContext<number>(TIP_DELAY.content);

/** Marks always-visible chrome: the tooltips inside open after 200 ms instead of 500. */
export function ChromeTips({ children }: { children: ReactNode }): React.ReactElement {
  return <TipDelay.Provider value={TIP_DELAY.chrome}>{children}</TipDelay.Provider>;
}

/**
 * A tooltip on `children` (one element: it becomes the trigger and keeps its own accessible name) naming the action
 * plus its shortcut: `shortcut` is an action id of `lib/actions.ts` (its keys come from the registry) or literal
 * keys ("J"). Icon-only `Button`s get one automatically; use `Tip` for other icon-only controls.
 */
export function Tip({
  label,
  shortcut,
  side = "top",
  sideOffset,
  align,
  disabled,
  closeOnClick,
  children,
}: {
  label: ReactNode;
  shortcut?: string;
  side?: TooltipPrimitive.Positioner.Props["side"];
  sideOffset?: number;
  align?: TooltipPrimitive.Positioner.Props["align"];
  disabled?: boolean;
  /** false keeps it open on click, e.g. to show "Copied" */
  closeOnClick?: boolean;
  children: ReactElement;
}): React.ReactElement {
  const delay = useContext(TipDelay);
  const keys = shortcut && (actionOf(shortcut) ? shortcutText(shortcut) : shortcut);
  return (
    <TooltipPrimitive.Root disabled={disabled}>
      <TooltipPrimitive.Trigger
        data-slot="tooltip-trigger"
        delay={delay}
        closeOnClick={closeOnClick}
        render={children}
      />
      <TooltipPopup side={side} sideOffset={sideOffset} align={align}>
        <span className="flex items-center gap-2">
          {label}
          {keys && (
            <kbd className="font-sans text-muted-foreground" data-slot="tooltip-shortcut">
              {keys}
            </kbd>
          )}
        </span>
      </TooltipPopup>
    </TooltipPrimitive.Root>
  );
}

export const TooltipCreateHandle: typeof TooltipPrimitive.createHandle =
  TooltipPrimitive.createHandle;

export const TooltipProvider: typeof TooltipPrimitive.Provider =
  TooltipPrimitive.Provider;

export const Tooltip: typeof TooltipPrimitive.Root = TooltipPrimitive.Root;

export function TooltipTrigger(
  props: TooltipPrimitive.Trigger.Props,
): React.ReactElement {
  const delay = useContext(TipDelay);
  return <TooltipPrimitive.Trigger data-slot="tooltip-trigger" delay={delay} {...props} />;
}

export function TooltipPopup({
  className,
  align = "center",
  sideOffset = 4,
  side = "top",
  anchor,
  children,
  portalProps,
  ...props
}: TooltipPrimitive.Popup.Props & {
  align?: TooltipPrimitive.Positioner.Props["align"];
  side?: TooltipPrimitive.Positioner.Props["side"];
  sideOffset?: TooltipPrimitive.Positioner.Props["sideOffset"];
  anchor?: TooltipPrimitive.Positioner.Props["anchor"];
  portalProps?: TooltipPrimitive.Portal.Props;
}): React.ReactElement {
  return (
    <TooltipPrimitive.Portal {...portalProps}>
      <TooltipPrimitive.Positioner
        align={align}
        anchor={anchor}
        className="z-50 h-(--positioner-height) w-(--positioner-width) max-w-(--available-width) transition-[top,left,right,bottom,transform] data-instant:transition-none"
        data-slot="tooltip-positioner"
        side={side}
        sideOffset={sideOffset}
      >
        <TooltipPrimitive.Popup
          className={cn(
            "relative flex h-(--popup-height,auto) w-(--popup-width,auto) max-w-70 origin-(--transform-origin) text-balance rounded-md border border-popover-border bg-popover not-dark:bg-clip-padding text-popover-foreground text-xs transition-[width,height,scale,opacity] before:pointer-events-none before:absolute before:inset-0 before:rounded-[calc(var(--radius-md)-1px)] spring-snappy data-ending-style:scale-96 data-starting-style:scale-90 data-ending-style:opacity-0 data-starting-style:opacity-0 data-ending-style:duration-(--duration-exit) data-ending-style:ease-out data-instant:transition-none",
            className,
          )}
          data-slot="tooltip-popup"
          {...props}
        >
          <TooltipPrimitive.Viewport
            className="relative size-full overflow-clip px-(--viewport-inline-padding) py-1 [--viewport-inline-padding:--spacing(2)] data-instant:transition-none **:data-current:data-ending-style:opacity-0 **:data-current:data-starting-style:opacity-0 **:data-previous:data-ending-style:opacity-0 **:data-previous:data-starting-style:opacity-0 **:data-current:w-[calc(var(--popup-width)-2*var(--viewport-inline-padding)-2px)] **:data-previous:w-[calc(var(--popup-width)-2*var(--viewport-inline-padding)-2px)] **:data-previous:truncate **:data-current:opacity-100 **:data-previous:opacity-100 **:data-current:transition-opacity **:data-previous:transition-opacity"
            data-slot="tooltip-viewport"
          >
            {children}
          </TooltipPrimitive.Viewport>
        </TooltipPrimitive.Popup>
      </TooltipPrimitive.Positioner>
    </TooltipPrimitive.Portal>
  );
}

export { TooltipPrimitive, TooltipPopup as TooltipContent };
