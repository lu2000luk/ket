// A Lucide icon by name (the lazy half of `EntityIcon`); an unknown name draws the generic shape icon.
import { Shapes } from "lucide-react";
import { cn } from "@/lib/utils";
import { LUCIDE } from "./lucide-set";

export default function LucideGlyph({
  name,
  size,
  className,
}: {
  name: string;
  size: number;
  className?: string;
}) {
  const Icon = LUCIDE.get(name) ?? Shapes;
  return (
    <Icon
      aria-hidden
      data-slot="entity-icon"
      style={{ width: size, height: size }}
      className={cn("shrink-0", className)}
    />
  );
}
