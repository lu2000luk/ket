"use client";

import { Tabs as TabsPrimitive } from "@base-ui/react/tabs";
import * as React from "react";
import { cn } from "@/lib/utils";
import {
  type SegmentedControlSize,
  segmentedControlIndicatorSurfaceClassName,
  segmentedControlItemLayoutClassName,
  segmentedControlItemSizeClassNames,
} from "@/components/ui/segmented-control";

// DESIGN.md "Tabs": navigation tabs are underline only (36 row, 13/500, gap 20, a neutral 2px indicator, horizontal
// scroll, never wrap). `variant="segmented"` is the segmented control look, for view modes only.
type TabsVariant = "default" | "underline" | "segmented";
type TabsSize = SegmentedControlSize;

const TabsListContext: React.Context<{ size: TabsSize; segmented: boolean }> =
  React.createContext<{ size: TabsSize; segmented: boolean }>({
    size: "default",
    segmented: false,
  });

export function Tabs({
  className,
  ...props
}: TabsPrimitive.Root.Props): React.ReactElement {
  return (
    <TabsPrimitive.Root
      className={cn(
        "flex min-w-0 flex-col gap-4 data-[orientation=vertical]:flex-row",
        className,
      )}
      data-slot="tabs"
      {...props}
    />
  );
}

export function TabsList({
  variant = "default",
  size = "default",
  className,
  children,
  ...props
}: TabsPrimitive.List.Props & {
  size?: TabsSize;
  variant?: TabsVariant;
}): React.ReactElement {
  const segmented = variant === "segmented";
  return (
    <TabsPrimitive.List
      className={cn(
        "relative z-0 flex items-center text-muted-foreground",
        "data-[orientation=vertical]:flex-col data-[orientation=vertical]:items-stretch",
        segmented
          ? "w-fit justify-center gap-x-0.5 rounded-lg bg-muted p-0.5"
          : "w-full min-w-0 gap-x-5 overflow-x-auto border-b [scrollbar-width:none] data-[orientation=vertical]:w-fit data-[orientation=vertical]:gap-y-1 data-[orientation=vertical]:border-e data-[orientation=vertical]:border-b-0",
        className,
        !segmented && "flex-nowrap!",
      )}
      data-size={size}
      data-slot="tabs-list"
      data-variant={segmented ? "segmented" : "underline"}
      {...props}
    >
      <TabsListContext.Provider value={{ size, segmented }}>
        {children}
      </TabsListContext.Provider>
      <TabsPrimitive.Indicator
        className={cn(
          "absolute bottom-0 left-0 h-(--active-tab-height) w-(--active-tab-width) translate-x-(--active-tab-left) -translate-y-(--active-tab-bottom)",
          // only the view-mode thumb slides; navigation tabs switch tens of times a day (and by arrow keys), so
          // their underline moves instantly
          segmented
            ? cn(
                "-z-1 transition-[width,translate] duration-200 ease-out motion-reduce:transition-none",
                segmentedControlIndicatorSurfaceClassName,
              )
            : "z-10 bg-foreground data-[orientation=horizontal]:h-0.5 data-[orientation=vertical]:w-0.5 data-[orientation=vertical]:-translate-x-px",
        )}
        data-slot="tab-indicator"
      />
    </TabsPrimitive.List>
  );
}

export function TabsTab({
  className,
  size,
  ...props
}: TabsPrimitive.Tab.Props & {
  size?: TabsSize;
}): React.ReactElement {
  const ctx = React.useContext(TabsListContext);
  const resolvedSize: TabsSize = size ?? ctx.size;

  return (
    <TabsPrimitive.Tab
      className={cn(
        "relative flex shrink-0 cursor-pointer items-center whitespace-nowrap font-medium outline-none transition-colors hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset data-disabled:pointer-events-none data-active:text-foreground data-disabled:opacity-64",
        ctx.segmented
          ? cn(
              "grow justify-center rounded-sm border border-transparent",
              segmentedControlItemLayoutClassName,
              segmentedControlItemSizeClassNames[resolvedSize],
            )
          : "h-9 gap-1.5 text-sm data-[orientation=vertical]:h-8 data-[orientation=vertical]:px-3 [&_svg:not([class*='size-'])]:size-4 [&_svg]:shrink-0",
        className,
      )}
      data-size={resolvedSize}
      data-slot="tabs-tab"
      {...props}
    />
  );
}

export function TabsPanel({
  className,
  ...props
}: TabsPrimitive.Panel.Props): React.ReactElement {
  return (
    <TabsPrimitive.Panel
      className={cn("flex-1 outline-none", className)}
      data-slot="tabs-content"
      {...props}
    />
  );
}

export {
  TabsPrimitive,
  TabsTab as TabsTrigger,
  TabsPanel as TabsContent,
  type TabsSize,
  type TabsVariant,
};
