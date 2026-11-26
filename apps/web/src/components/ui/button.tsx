"use client";

import { mergeProps } from "@base-ui/react/merge-props";
import { useRender } from "@base-ui/react/use-render";
import { cva, type VariantProps } from "class-variance-authority";
import type * as React from "react";
import { ariaKeys } from "@/lib/actions";
import { cn } from "@/lib/utils";
import { Spinner } from "@/components/ui/spinner";
import { Tip } from "@/components/ui/tooltip";

// DESIGN.md "Buttons": one size table (height / padding-x / gap / icon) with no breakpoint flips; icons take the
// label's color at full strength (disabled dims the whole control); icon-only ghost/outline icons are muted.
export const buttonVariants = cva(
  "relative inline-flex shrink-0 cursor-pointer items-center justify-center gap-1.5 whitespace-nowrap rounded-lg border font-medium text-sm outline-none transition-[background-color,scale] duration-(--duration-fast) ease-out not-disabled:active:scale-[0.97] pointer-coarse:after:absolute pointer-coarse:after:size-full pointer-coarse:after:min-h-11 pointer-coarse:after:min-w-11 focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-2 focus-visible:ring-offset-background disabled:pointer-events-none disabled:opacity-64 data-loading:select-none data-loading:text-transparent [&_svg:not([class*='size-'])]:size-4 [&_svg]:pointer-events-none [&_svg]:shrink-0",
  {
    defaultVariants: {
      size: "default",
      variant: "default",
    },
    variants: {
      size: {
        // 24 / 28 / 32 / 36 with padding 8 / 10 / 12 / 14 (1px of it is the border)
        xs: "h-6 gap-1 rounded-md px-[calc(--spacing(2)-1px)] text-xs [&_svg:not([class*='size-'])]:size-3.5",
        sm: "h-7 px-[calc(--spacing(2.5)-1px)]",
        default: "h-8 px-[calc(--spacing(3)-1px)]",
        lg: "h-9 gap-2 px-[calc(--spacing(3.5)-1px)] text-section font-medium",
        xl: "h-10 gap-2 px-[calc(--spacing(4)-1px)] text-section font-medium [&_svg:not([class*='size-'])]:size-5",
        "icon-xs": "size-6 rounded-md [&_svg:not([class*='size-'])]:size-3.5",
        "icon-sm": "size-7",
        icon: "size-8",
        "icon-lg": "size-9",
        "icon-xl": "size-10 [&_svg:not([class*='size-'])]:size-5",
      },
      variant: {
        default:
          "border-primary bg-primary text-primary-foreground hover:bg-primary/90 data-pressed:bg-primary/90 *:data-[slot=button-loading-indicator]:text-primary-foreground",
        destructive:
          "border-destructive bg-destructive text-white hover:bg-destructive/90 data-pressed:bg-destructive/90 *:data-[slot=button-loading-indicator]:text-white",
        "destructive-outline":
          "border-gray-500 bg-background text-destructive-foreground hover:border-destructive/32 hover:bg-destructive/4 data-pressed:border-destructive/32 data-pressed:bg-destructive/4 *:data-[slot=button-loading-indicator]:text-foreground",
        ghost:
          "border-transparent text-foreground hover:bg-accent data-pressed:bg-accent *:data-[slot=button-loading-indicator]:text-foreground",
        link: "border-transparent text-foreground underline-offset-4 hover:underline data-pressed:underline *:data-[slot=button-loading-indicator]:text-foreground",
        outline:
          "border-gray-500 bg-background text-foreground hover:bg-muted data-pressed:bg-muted *:data-[slot=button-loading-indicator]:text-foreground",
        secondary:
          "border-transparent bg-secondary text-secondary-foreground hover:bg-secondary/90 data-pressed:bg-secondary/90 *:data-[slot=button-loading-indicator]:text-secondary-foreground [:active,[data-pressed]]:bg-secondary/80",
      },
    },
    compoundVariants: [
      {
        variant: ["ghost", "outline"],
        size: ["icon-xs", "icon-sm", "icon", "icon-lg", "icon-xl"],
        class:
          "text-muted-foreground hover:text-foreground data-pressed:text-foreground aria-pressed:text-foreground data-popup-open:text-foreground",
      },
    ],
  },
);

export interface ButtonProps extends useRender.ComponentProps<"button"> {
  variant?: VariantProps<typeof buttonVariants>["variant"];
  size?: VariantProps<typeof buttonVariants>["size"];
  loading?: boolean;
  /**
   * The tooltip (DESIGN.md "Tooltips"). Icon-only sizes show their `aria-label` (or `title`) by default; `false`
   * turns it off; text buttons show none unless one is given (their label already says it).
   */
  tooltip?: React.ReactNode | false;
  /** an action id of `lib/actions.ts` (or literal keys): shown in the tooltip, and as `aria-keyshortcuts` */
  shortcut?: string;
  tooltipSide?: "top" | "bottom" | "left" | "right" | "inline-start" | "inline-end";
}

const ICON_SIZES = new Set(["icon-xs", "icon-sm", "icon", "icon-lg", "icon-xl"]);

export function Button({
  className,
  variant,
  size,
  render,
  children,
  loading = false,
  disabled: disabledProp,
  tooltip,
  shortcut,
  tooltipSide,
  title,
  ...rest
}: ButtonProps): React.ReactElement {
  const label = tooltip ?? rest["aria-label"] ?? title;
  const tip = tooltip !== false && !!label && (tooltip != null || ICON_SIZES.has(size ?? ""));
  // the tooltip replaces the native `title` (no double tooltip); a title-only button keeps it as its name
  const props = tip
    ? { ...rest, "aria-label": rest["aria-label"] ?? (typeof title === "string" ? title : undefined) }
    : { ...rest, title };
  const keyshortcuts = shortcut ? ariaKeys(shortcut) : undefined;
  const isDisabled: boolean = Boolean(loading || disabledProp);
  const typeValue: React.ButtonHTMLAttributes<HTMLButtonElement>["type"] =
    render ? undefined : "button";

  const defaultProps = {
    children: (
      <>
        {children}
        {loading && (
          <Spinner
            className="pointer-events-none absolute"
            data-slot="button-loading-indicator"
          />
        )}
      </>
    ),
    className: cn(buttonVariants({ className, size, variant })),
    "aria-disabled": loading || undefined,
    "data-loading": loading ? "" : undefined,
    "data-slot": "button",
    "aria-keyshortcuts": keyshortcuts,
    disabled: isDisabled,
    type: typeValue,
  };

  const element = useRender({
    defaultTagName: "button",
    props: mergeProps<"button">(defaultProps, props),
    render,
  });
  return tip ? (
    <Tip label={label} shortcut={shortcut} side={tooltipSide}>
      {element}
    </Tip>
  ) : (
    element
  );
}
