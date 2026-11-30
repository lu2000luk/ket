// The one show/hide block (DESIGN.md "Disclosure"), in place of native <details>: a button with a chevron that turns
// 90° and a panel that opens by height. Mouse toggles animate (grid rows + opacity, 180 ms ease-out, chevron 120 ms);
// keyboard toggles and reduced motion do not (DESIGN.md "Motion"). The panel mounts on first open (JSON trees and
// tables inside cost nothing while closed) and stays mounted, inert, so it can animate shut.
import { ChevronRight } from "lucide-react";
import { type ReactNode, useId, useState } from "react";
import { cn } from "@/lib/utils";

export function Disclosure({
  title,
  children,
  defaultOpen = false,
  className,
  triggerClassName,
  panelClassName,
}: {
  /** the trigger's content, after the chevron */
  title: ReactNode;
  children: ReactNode;
  defaultOpen?: boolean;
  className?: string;
  /** replaces the default trigger look (13/500, muted until hover) */
  triggerClassName?: string;
  panelClassName?: string;
}) {
  const [open, setOpen] = useState(defaultOpen);
  const [seen, setSeen] = useState(defaultOpen);
  const [instant, setInstant] = useState(true);
  const region = useId();
  return (
    <div data-slot="disclosure" data-open={open || undefined} className={cn("min-w-0", className)}>
      <button
        type="button"
        aria-expanded={open}
        aria-controls={region}
        onClick={(e) => {
          setInstant(e.detail === 0);
          setSeen(true);
          setOpen(!open);
        }}
        className={cn(
          "group/disc flex w-full min-w-0 cursor-pointer items-center gap-1.5 text-start outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background",
          triggerClassName ??
            "min-h-7 w-fit rounded-md font-medium text-body text-muted-foreground hover:text-foreground",
        )}
      >
        <ChevronRight
          aria-hidden
          data-instant={instant || undefined}
          className={cn(
            "size-3.5 shrink-0 text-muted-foreground transition-transform duration-(--duration-fast) ease-out group-hover/disc:text-foreground data-instant:transition-none motion-reduce:transition-none",
            open && "rotate-90",
          )}
        />
        {title}
      </button>
      <div
        id={region}
        inert={!open}
        aria-hidden={!open || undefined}
        data-instant={instant || undefined}
        style={{ gridTemplateRows: open ? "1fr" : "0fr", opacity: open ? 1 : 0 }}
        className="grid transition-[grid-template-rows,opacity] duration-(--duration-popover) ease-out data-instant:transition-none motion-reduce:transition-none"
      >
        {/* clips while it moves; the 4px of padding around it keeps the focus rings inside visible */}
        <div className="-mx-1 min-h-0 overflow-hidden px-1">
          {seen && <div className={cn("pt-2 pb-1", panelClassName)}>{children}</div>}
        </div>
      </div>
    </div>
  );
}
