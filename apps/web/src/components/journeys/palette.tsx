// The journey builder's node palette (05 §11.9): the built-in node types plus the env's custom script nodes
// (`journeys.node_types`), filtered as you type (arrows move, Enter adds). Items can also be dragged onto the canvas.
// It opens from the toolbar's "+" (or `/`) and from an edge dragged out into empty space.
import { Link } from "@tanstack/react-router";
import {
  Clock,
  Gift,
  Hourglass,
  LogOut,
  type LucideIcon,
  Mail,
  MessageSquare,
  Shuffle,
  Split,
  Zap,
} from "lucide-react";
import { useMemo, useState } from "react";
import { EntityIcon } from "@/components/icons/entity-icon";
import type { CustomNodeType } from "@/components/journeys/custom-node-form";
import { useScope } from "@/components/scripts/parts";
import { Input } from "@/components/ui/input";
import { type MessageKey, t } from "@/lib/i18n";
import type { NodeTypeDef } from "@/lib/journeys";
import { cn } from "@/lib/utils";

export const TYPE_ICONS: Record<string, LucideIcon> = {
  wait: Clock,
  wait_until: Hourglass,
  branch: Split,
  split: Shuffle,
  send: Mail,
  send_broadcast: Mail,
  in_app: MessageSquare,
  action: Zap,
  grant_offer: Gift,
  exit: LogOut,
};

const GROUPS: [MessageKey, string[]][] = [
  ["journeys.group_flow", ["wait", "wait_until", "branch", "split", "exit"]],
  ["journeys.group_messages", ["send", "in_app"]],
  ["journeys.group_actions", ["action", "grant_offer"]],
];

/** The drag payload type of palette items (`<type>` or `custom:<slug>`). */
export const DRAG_TYPE = "application/x-ket-journey-node";

export interface PaletteItem {
  type: string;
  def?: CustomNodeType;
}

/** A node type's display name: the custom node's `name`, the server's name of a built-in, else ours. */
export function typeName(type: string, defs: NodeTypeDef[], node?: unknown): string {
  if (type === "custom") {
    const d = defs.find((x) => x.custom === true && x.node === node);
    return d?.name ?? String(node ?? t("journeys.type_custom"));
  }
  return (
    defs.find((x) => x.type === type && !x.custom)?.name ?? t(`journeys.type_${type}` as MessageKey)
  );
}

export function TypeIcon({
  type,
  def,
  className,
}: {
  type: string;
  def?: { icon?: string | null };
  className?: string;
}) {
  if (type === "custom")
    return (
      <EntityIcon
        icon={{ type: "icon", value: def?.icon || "puzzle" }}
        className={cn("text-muted-foreground", className)}
      />
    );
  const I = TYPE_ICONS[type] ?? Zap;
  return <I aria-hidden className={cn("size-4 shrink-0 text-muted-foreground", className)} />;
}

export function Palette({
  defs,
  onPick,
}: {
  defs: NodeTypeDef[];
  onPick: (item: PaletteItem) => void;
}) {
  const { org, project, env } = useScope();
  const [q, setQ] = useState("");
  const [active, setActive] = useState(0);
  const custom = defs.filter((d): d is CustomNodeType => d.custom === true && !d.conflict);
  const groups = useMemo(() => {
    const f = q.trim().toLowerCase();
    const hit = (s: string) => !f || s.toLowerCase().includes(f);
    const out: { title: MessageKey; items: PaletteItem[] }[] = GROUPS.map(([title, types]) => ({
      title,
      items: types.filter((ty) => hit(typeName(ty, defs)) || hit(ty)).map((type) => ({ type })),
    }));
    out.push({
      title: "journeys.group_script",
      items: custom
        .filter((d) => hit(d.name) || hit(d.node))
        .map((def) => ({ type: "custom", def })),
    });
    return out.filter((g) => g.items.length > 0);
  }, [q, defs, custom]);
  const flat = groups.flatMap((g) => g.items);
  const pick = (i: PaletteItem | undefined) => i && onPick(i);
  let n = -1;
  return (
    <div className="flex w-64 flex-col gap-2">
      <Input
        autoFocus
        size="sm"
        aria-label={t("journeys.palette_filter")}
        placeholder={t("journeys.palette_filter")}
        value={q}
        role="combobox"
        aria-expanded
        aria-controls="journey-palette"
        aria-activedescendant={flat.length ? `journey-palette-${active}` : undefined}
        onChange={(e) => {
          setQ(e.target.value);
          setActive(0);
        }}
        onKeyDown={(e) => {
          if (e.key === "ArrowDown") {
            e.preventDefault();
            setActive((a) => Math.min(flat.length - 1, a + 1));
          } else if (e.key === "ArrowUp") {
            e.preventDefault();
            setActive((a) => Math.max(0, a - 1));
          } else if (e.key === "Enter") {
            e.preventDefault();
            pick(flat[active]);
          }
        }}
      />
      <div
        id="journey-palette"
        role="listbox"
        aria-label={t("journeys.palette")}
        className="-mx-1 flex max-h-80 flex-col overflow-y-auto"
      >
        {groups.length === 0 && (
          <p className="px-2 py-1.5 text-body text-muted-foreground">
            {t("journeys.palette_none")}
          </p>
        )}
        {groups.map((g) => (
          // biome-ignore lint/a11y/useSemanticElements: an ARIA group of options inside a listbox, not a form fieldset
          <div key={g.title} role="group" aria-label={t(g.title)} className="flex flex-col">
            <div className="px-2 pt-2 pb-1 font-medium text-meta text-muted-foreground">
              {t(g.title)}
            </div>
            {g.items.map((it) => {
              n++;
              const i = n;
              const name = it.def ? it.def.name : typeName(it.type, defs);
              return (
                <div
                  key={it.def ? `custom:${it.def.node}` : it.type}
                  id={`journey-palette-${i}`}
                  role="option"
                  aria-selected={i === active}
                  tabIndex={-1}
                  draggable
                  onDragStart={(e) => {
                    e.dataTransfer.setData(DRAG_TYPE, it.def ? `custom:${it.def.node}` : it.type);
                    e.dataTransfer.effectAllowed = "copy";
                  }}
                  onMouseEnter={() => setActive(i)}
                  onClick={() => pick(it)}
                  onKeyDown={(e) => e.key === "Enter" && pick(it)}
                  className={cn(
                    "flex h-7 cursor-default select-none items-center gap-2 rounded-md px-2 text-body",
                    i === active && "bg-accent text-accent-foreground",
                  )}
                >
                  <TypeIcon type={it.type} def={it.def} />
                  <span className="min-w-0 flex-1 truncate">{name}</span>
                  {it.def && (
                    <span className="truncate font-mono text-meta text-muted-foreground">
                      {it.def.node}
                    </span>
                  )}
                </div>
              );
            })}
          </div>
        ))}
      </div>
      <Link
        to="/$org/$project/$env/hooks"
        params={{ org: org.slug, project: project.slug, env: env.slug }}
        search={{ tab: "nodes" }}
        className="border-t px-1 pt-2 text-meta text-muted-foreground hover:text-foreground"
      >
        {t("journeys.manage_nodes")}
      </Link>
    </div>
  );
}
