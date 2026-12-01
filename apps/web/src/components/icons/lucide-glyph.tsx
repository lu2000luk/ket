// A Lucide icon by name (the lazy half of `EntityIcon` and the Icons tab's cells): drawn from the set's data
// (lucide-set.ts) through lucide's `Icon`; an unknown name draws the generic shape.
import { Icon, Shapes } from "lucide-react";
import { cn } from "@/lib/utils";
import { lucideNode } from "./lucide-set";

export default function LucideGlyph({
  name,
  size,
  className,
}: {
  name: string;
  size: number;
  className?: string;
}) {
  const node = lucideNode(name);
  const props = {
    "aria-hidden": true,
    "data-slot": "entity-icon",
    style: { width: size, height: size },
    className: cn("shrink-0", className),
  };
  return node ? <Icon iconNode={node} {...props} /> : <Shapes {...props} />;
}
