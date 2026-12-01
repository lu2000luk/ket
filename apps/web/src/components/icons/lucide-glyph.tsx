// A Lucide icon by name (the lazy half of `EntityIcon`): loads only the part of the set holding the name
// (`./lucide/<from>-<to>.ts`, by first letter); an unknown name, or a part that fails to load, draws the generic shape.
import { type LucideIcon, Shapes } from "lucide-react";
import { use } from "react";
import { cn } from "@/lib/utils";
import type { IconModule } from "./lucide-set";

const parts = import.meta.glob<Record<string, IconModule>>("./lucide/*.ts", { import: "default" });
const loaded = new Map<string, Promise<Map<string, LucideIcon>>>();

function partOf(name: string): Promise<Map<string, LucideIcon>> | null {
  const c = name.charAt(0);
  const key = Object.keys(parts).find((k) => {
    const [from, to = from] = k.slice(k.lastIndexOf("/") + 1, -".ts".length).split("-");
    return c >= from && c <= to;
  });
  if (!key) return null;
  let part = loaded.get(key);
  if (!part) {
    part = parts[key]().then(
      (mods) =>
        new Map(
          Object.entries(mods).map(([path, mod]) => [
            path.slice(path.lastIndexOf("/") + 1, -".mjs".length),
            mod.default,
          ]),
        ),
      () => new Map(),
    );
    loaded.set(key, part);
  }
  return part;
}

export default function LucideGlyph({
  name,
  size,
  className,
}: {
  name: string;
  size: number;
  className?: string;
}) {
  const part = partOf(name);
  const Icon = (part && use(part).get(name)) || Shapes;
  return (
    <Icon
      aria-hidden
      data-slot="entity-icon"
      style={{ width: size, height: size }}
      className={cn("shrink-0", className)}
    />
  );
}
