"use client";

import { Avatar as AvatarPrimitive } from "@base-ui/react/avatar";
import type React from "react";
import { initialsOf, personSeed, useIdenticon } from "@/lib/identicon";
import { cn } from "@/lib/utils";

const AVATAR_GROUP_CUT =
  "url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 2 2'%3E%3Ccircle cx='1' cy='1' r='1'/%3E%3C/svg%3E\")";

export function Avatar({
  className,
  ...props
}: AvatarPrimitive.Root.Props): React.ReactElement {
  return (
    <AvatarPrimitive.Root
      className={cn(
        "relative isolate inline-flex size-(--avatar-size,--spacing(8)) shrink-0 select-none items-center justify-center overflow-hidden rounded-full align-middle font-medium text-[calc(var(--avatar-size,--spacing(8))*0.375)]/none",
        className,
      )}
      data-slot="avatar"
      {...props}
    />
  );
}

export function AvatarImage({
  className,
  ...props
}: AvatarPrimitive.Image.Props): React.ReactElement {
  return (
    <AvatarPrimitive.Image
      className={cn(
        "absolute inset-0 z-10 size-full rounded-[inherit] object-cover data-error:invisible data-loading:invisible",
        className,
      )}
      data-slot="avatar-image"
      {...props}
    />
  );
}

/**
 * Shown when there is no image (or it failed). With a `seed` it is the generated glass icon (DESIGN.md "Avatars and
 * entity icons") and the children (initials) become its accessible text only; until the style module has loaded the
 * initials show.
 */
export function AvatarFallback({
  className,
  seed,
  size = 32,
  children,
  ...props
}: AvatarPrimitive.Fallback.Props & {
  seed?: string | null;
  /** the rendered size in CSS px (16, 20, 24 or 32) */
  size?: number;
}): React.ReactElement {
  const uri = useIdenticon(seed, size);
  return (
    <AvatarPrimitive.Fallback
      className={cn(
        "absolute inset-0 flex size-full items-center justify-center rounded-[inherit] bg-border",
        uri && "bg-transparent",
        className,
      )}
      data-slot="avatar-fallback"
      {...props}
    >
      {uri ? (
        <>
          {/* a 1px inset outline keeps the glass edge visible on light and dark surfaces (no shadow) */}
          <img
            src={uri}
            alt=""
            aria-hidden
            draggable={false}
            className="size-full rounded-[inherit] outline-1 outline-black/10 -outline-offset-1 dark:outline-white/10"
          />
          <span className="sr-only">{children}</span>
        </>
      ) : (
        children
      )}
    </AvatarPrimitive.Fallback>
  );
}

const SIZE = { 16: "size-4", 20: "size-5", 24: "size-6", 32: "size-8" } as const;

/** A person's glass icon (a circle): seeded by display name, else email, else id; initials as its accessible text. */
export function PersonAvatar({
  name,
  email,
  id,
  src,
  size = 20,
  className,
}: {
  name?: string | null;
  email?: string | null;
  id?: string | null;
  src?: string | null;
  size?: keyof typeof SIZE;
  className?: string;
}): React.ReactElement {
  const seed = personSeed({ name, email, id });
  return (
    <EntityAvatar
      seed={seed}
      label={initialsOf(name?.trim() || email?.trim() || id || "")}
      src={src}
      size={size}
      className={className}
    />
  );
}

/**
 * A generated icon for an entity without an image: people are circles, orgs and projects 6px-radius squares. `label`
 * (initials or the first letter) is the accessible text; `src` (an uploaded image) wins when it loads. Next to the
 * entity's visible name the icon is decorative (hidden from assistive tech, so it does not repeat in link names);
 * pass `decorative={false}` when it stands alone.
 */
export function EntityAvatar({
  seed,
  label,
  src,
  size = 24,
  shape = "circle",
  decorative = true,
  className,
}: {
  decorative?: boolean;
  seed: string;
  label: string;
  src?: string | null;
  size?: keyof typeof SIZE;
  shape?: "circle" | "square";
  className?: string;
}): React.ReactElement {
  return (
    <Avatar
      aria-hidden={decorative || undefined}
      className={cn(
        SIZE[size],
        "text-[10px]",
        shape === "square" && "rounded-lg",
        className,
      )}
    >
      {src && <AvatarImage src={src} alt="" />}
      <AvatarFallback seed={seed} size={size}>
        {label}
      </AvatarFallback>
    </Avatar>
  );
}

export interface AvatarGroupProps extends React.ComponentProps<"div"> {
  topmost?: "first" | "last";
}

export function AvatarGroup({
  className,
  style,
  topmost = "first",
  ...props
}: AvatarGroupProps): React.ReactElement {
  return (
    <div
      className={cn(
        "flex w-fit items-center",
        "[--avatar-group-size:var(--avatar-size,--spacing(8))]",
        "[--avatar-group-gap:var(--avatar-gap,calc(var(--avatar-group-size)/16))]",
        "[--avatar-group-overlap:var(--avatar-overlap,calc(var(--avatar-group-size)*0.3))]",
        "[--avatar-group-cut-end:calc(var(--avatar-group-size)*1.5-var(--avatar-group-overlap))]",
        "[--avatar-group-cut-radius:calc(var(--avatar-group-size)/2+var(--avatar-group-gap))]",
        "[--avatar-group-cut-start:calc(var(--avatar-group-overlap)-var(--avatar-group-size)/2)]",
        "[--avatar-group-mask-position:0_0,calc(var(--avatar-group-cut-x)-var(--avatar-group-cut-radius))_50%]",
        "[--avatar-group-mask-size:100%_100%,calc(var(--avatar-group-cut-radius)*2)_calc(var(--avatar-group-cut-radius)*2)]",
        "[--avatar-group-mask:none]",
        "supports-[mask-composite:subtract]:[--avatar-group-mask:var(--avatar-group-cut-image),var(--avatar-group-cut-image)]",
        "[--avatar-group-nudge:var(--avatar-nudge,calc((var(--avatar-group-overlap)+var(--avatar-group-gap))*0.3))]",
        "*:not-first:-ms-(--avatar-group-overlap)",
        topmost === "first"
          ? "*:not-first:mask-(--avatar-group-mask) *:not-first:mask-subtract *:not-first:mask-position-(--avatar-group-mask-position) *:not-first:mask-no-repeat *:not-first:mask-size-(--avatar-group-mask-size) [--avatar-group-cut-x:var(--avatar-group-cut-start)] *:not-first:*:data-[slot=avatar-fallback]:ps-[calc(var(--avatar-group-nudge)*2)] supports-[mask-composite:subtract]:*:not-first:rounded-none rtl:[--avatar-group-cut-x:var(--avatar-group-cut-end)]"
          : "*:not-last:mask-(--avatar-group-mask) *:not-last:mask-subtract *:not-last:mask-position-(--avatar-group-mask-position) *:not-last:mask-no-repeat *:not-last:mask-size-(--avatar-group-mask-size) [--avatar-group-cut-x:var(--avatar-group-cut-end)] *:not-last:*:data-[slot=avatar-fallback]:pe-[calc(var(--avatar-group-nudge)*2)] supports-[mask-composite:subtract]:*:not-last:rounded-none rtl:[--avatar-group-cut-x:var(--avatar-group-cut-start)]",
        className,
      )}
      data-slot="avatar-group"
      data-topmost={topmost}
      style={
        {
          "--avatar-group-cut-image": AVATAR_GROUP_CUT,
          ...style,
        } as React.CSSProperties
      }
      {...props}
    />
  );
}

export function AvatarGroupCount({
  children,
  className,
  ...props
}: AvatarPrimitive.Root.Props): React.ReactElement {
  return (
    <Avatar
      className={cn("text-muted-foreground", className)}
      data-slot="avatar-group-count"
      {...props}
    >
      <AvatarFallback>{children}</AvatarFallback>
    </Avatar>
  );
}

export { AvatarPrimitive };
