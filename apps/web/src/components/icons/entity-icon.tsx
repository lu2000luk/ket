// The icon of a dashboard, insight, flag, experiment or event definition (owner item 3n, DESIGN.md "Entity icons"):
// an emoji drawn with the self-hosted Twemoji SVGs (`/emoji/<codepoints>.svg`), a Lucide icon in a theme color (the
// icon set is a lazy chunk), or an uploaded image (`/api/v1/icons/<sha256>.<ext>`). Without one, `kind` draws the
// entity's own Lucide icon, muted, so lists and menus keep one icon column. Light: no data loads until an icon of
// type `icon` shows up.
import {
  BarChart3,
  BookOpen,
  Flag,
  FlaskConical,
  LayoutDashboard,
  type LucideIcon,
} from "lucide-react";
import { lazy, Suspense, useState } from "react";
import { cn } from "@/lib/utils";
import { twemojiFile } from "./emoji-file";

export interface IconSpec {
  type: "emoji" | "icon" | "image";
  value: string;
  color?: string | null;
}

/** What the update Ops take: an icon, or a new image upload as base64. */
export type IconInput = IconSpec | { type: "image"; data: string };

export type EntityKind = "dashboard" | "insight" | "flag" | "experiment" | "event";

/** The nav icon of each entity's area (lib/nav.ts), the fallback when an entity has no icon. */
export const KIND_ICONS: Record<EntityKind, LucideIcon> = {
  dashboard: LayoutDashboard,
  insight: BarChart3,
  flag: Flag,
  experiment: FlaskConical,
  event: BookOpen,
};

/** The theme color tokens an icon may take (the server's `Ket.Types.Icon.colors/0`), as text classes. */
export const ICON_COLORS: Record<string, string> = {
  brand: "text-brand",
  "chart-1": "text-chart-1",
  "chart-2": "text-chart-2",
  "chart-3": "text-chart-3",
  "chart-4": "text-chart-4",
  "chart-5": "text-chart-5",
  "chart-6": "text-chart-6",
  "chart-7": "text-chart-7",
  "chart-8": "text-chart-8",
  "chart-9": "text-chart-9",
  "chart-10": "text-chart-10",
  success: "text-success",
  warning: "text-warning",
  destructive: "text-destructive",
  info: "text-info",
};

export const emojiSrc = (emoji: string) => `/emoji/${twemojiFile(emoji)}.svg`;
/** An uploaded file's URL; a `data:` URL (an upload still being saved) as is. */
export const imageSrc = (file: string) =>
  file.startsWith("data:") ? file : `/api/v1/icons/${encodeURIComponent(file)}`;

/** A narrowing read of an Op output's `icon` (anything else is no icon). */
export function iconOf(v: unknown): IconSpec | null {
  if (typeof v !== "object" || v === null) return null;
  const { type, value, color } = v as Record<string, unknown>;
  if ((type !== "emoji" && type !== "icon" && type !== "image") || typeof value !== "string")
    return null;
  return typeof color === "string" ? { type, value, color } : { type, value };
}

const LucideByName = lazy(() => import("./lucide-glyph"));

export function EntityIcon({
  icon,
  kind,
  size = 16,
  className,
}: {
  icon?: IconSpec | null;
  /** the fallback icon when there is none (nothing is drawn without both) */
  kind?: EntityKind;
  /** the box in CSS px; emoji and images fill it, Lucide icons too (the stroke stays 1.5) */
  size?: number;
  className?: string;
}) {
  const box = { width: size, height: size };
  const [broken, setBroken] = useState<string | null>(null);
  if (!icon || (icon.type === "image" && broken === icon.value)) {
    if (!kind) return null;
    const Fallback = KIND_ICONS[kind];
    return (
      <Fallback
        aria-hidden
        data-slot="entity-icon"
        style={box}
        className={cn("shrink-0 text-muted-foreground", className)}
      />
    );
  }
  if (icon.type === "icon")
    return (
      <Suspense
        fallback={
          <span aria-hidden data-slot="entity-icon" style={box} className="inline-block shrink-0" />
        }
      >
        <LucideByName
          name={icon.value}
          size={size}
          className={cn(ICON_COLORS[icon.color ?? ""], className)}
        />
      </Suspense>
    );
  if (icon.type === "emoji" && broken === icon.value)
    // an emoji newer than the vendored set: the system font draws it
    return (
      <span
        aria-hidden
        data-slot="entity-icon"
        style={{ ...box, fontSize: size * 0.85, lineHeight: `${size}px` }}
        className={cn("inline-block shrink-0 text-center", className)}
      >
        {icon.value}
      </span>
    );
  return (
    <img
      alt=""
      aria-hidden
      data-slot="entity-icon"
      draggable={false}
      decoding="async"
      src={icon.type === "emoji" ? emojiSrc(icon.value) : imageSrc(icon.value)}
      width={size}
      height={size}
      onError={() => setBroken(icon.value)}
      className={cn(
        "shrink-0 select-none",
        icon.type === "image" && "rounded-sm object-cover",
        className,
      )}
    />
  );
}

/** A label with its entity icon in front (lists, menus, options, breadcrumbs): 16 icon, 8 gap by default. */
export function WithIcon({
  icon,
  kind,
  size = 16,
  className,
  children,
}: {
  icon?: IconSpec | null;
  kind?: EntityKind;
  size?: number;
  className?: string;
  children: React.ReactNode;
}) {
  return (
    <span className={cn("inline-flex min-w-0 items-center gap-2", className)}>
      <EntityIcon icon={icon} kind={kind} size={size} />
      <span className="min-w-0 truncate">{children}</span>
    </span>
  );
}
