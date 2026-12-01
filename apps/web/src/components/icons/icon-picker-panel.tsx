// The icon picker's popup (owner item 3n, after Notion's): tabs Emoji | Icons | Upload and Remove; a lazy chunk with
// the emoji data set (the emoji images and the Lucide set are further chunks, loaded when they show).
import {
  Apple,
  Clock,
  Flag,
  Hand,
  Heart,
  Leaf,
  Lightbulb,
  type LucideIcon,
  Plane,
  Shuffle,
  Smile,
  Volleyball,
} from "lucide-react";
import { lazy, Suspense, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Spinner } from "@/components/ui/spinner";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { emojiStore } from "./emoji-chunks";
import emojiJson from "./emoji-data.json?raw";
import { emojiSrc, type IconInput, type IconSpec } from "./entity-icon";
import { type GridSection, IconGrid } from "./icon-grid";
import {
  type EmojiData,
  type EmojiRow,
  readRecent,
  readTone,
  searchEmoji,
  withTone,
  writeTone,
} from "./picker-model";
import { UploadTab } from "./upload-tab";

const EMOJI = JSON.parse(emojiJson) as EmojiData;
const CHUNKS: Record<string, () => Promise<{ default: Record<string, string> }>> = {
  "smileys-emotion": () => import("virtual:emoji/smileys-emotion"),
  "people-body": () => import("virtual:emoji/people-body"),
  "animals-nature": () => import("virtual:emoji/animals-nature"),
  "food-drink": () => import("virtual:emoji/food-drink"),
  "travel-places": () => import("virtual:emoji/travel-places"),
  activities: () => import("virtual:emoji/activities"),
  objects: () => import("virtual:emoji/objects"),
  symbols: () => import("virtual:emoji/symbols"),
  flags: () => import("virtual:emoji/flags"),
  "tone-1": () => import("virtual:emoji/tone-1"),
  "tone-2": () => import("virtual:emoji/tone-2"),
  "tone-3": () => import("virtual:emoji/tone-3"),
  "tone-4": () => import("virtual:emoji/tone-4"),
  "tone-5": () => import("virtual:emoji/tone-5"),
};
const SVGS = emojiStore(EMOJI, async (chunk) => {
  const get = CHUNKS[chunk];
  if (!get) throw new Error(`no emoji chunk ${chunk}`);
  return (await get()).default;
});
// the first screen's chunk loads with this one
SVGS.ensure(EMOJI[0]?.[1][0]?.[0] ?? "");
// rendered directly once loaded (see icon-picker.tsx)
let iconsTab: typeof import("./icons-tab") | undefined;
const loadIcons = () => import("./icons-tab").then((m) => (iconsTab = m));
const LazyIconsTab = lazy(loadIcons);

const GROUP_ICONS: Record<string, LucideIcon> = {
  "smileys-emotion": Smile,
  "people-body": Hand,
  "animals-nature": Leaf,
  "food-drink": Apple,
  "travel-places": Plane,
  activities: Volleyball,
  objects: Lightbulb,
  symbols: Heart,
  flags: Flag,
};

export type PickerTab = "emoji" | "icons" | "upload";

export default function IconPickerPanel({
  value,
  member,
  onPick,
  onRemove,
}: {
  value: IconSpec | null;
  member: string;
  onPick: (icon: IconInput) => void;
  onRemove: () => void;
}) {
  const [tab, setTab] = useState<PickerTab>(
    value?.type === "icon" ? "icons" : value?.type === "image" ? "upload" : "emoji",
  );
  // read once per open: picks made while it is open show up next time (rows never move under the pointer)
  const [recent] = useState(() => readRecent(member));
  // chosen when the tab opens (the Icons panel is unmounted while another tab shows)
  const [IconsTab, setIconsTab] = useState(() => iconsTab?.default ?? LazyIconsTab);
  // the Icons tab's chunk (the Lucide set) loads once the emoji are up
  useEffect(() => {
    const id = setTimeout(loadIcons, 500);
    return () => clearTimeout(id);
  }, []);
  return (
    <Tabs
      value={tab}
      onValueChange={(v) => {
        if (v === "icons" && iconsTab) setIconsTab(() => iconsTab?.default ?? LazyIconsTab);
        setTab(v as PickerTab);
      }}
      className="gap-2"
    >
      <div className="flex items-center justify-between gap-2 border-b px-2">
        <TabsList className="w-auto border-b-0">
          <TabsTab value="emoji">{t("icons.emoji")}</TabsTab>
          <TabsTab value="icons">{t("icons.icons")}</TabsTab>
          <TabsTab value="upload">{t("icons.upload")}</TabsTab>
        </TabsList>
        {value && (
          <Button variant="ghost" size="xs" onClick={onRemove}>
            {t("icons.remove")}
          </Button>
        )}
      </div>
      <TabsPanel value="emoji">
        <EmojiTab
          member={member}
          recent={recent}
          onPick={(e) => onPick({ type: "emoji", value: e })}
        />
      </TabsPanel>
      <TabsPanel value="icons">
        <Suspense
          fallback={
            <div className="flex h-[22.5rem] items-center justify-center">
              <Spinner className="text-muted-foreground" />
            </div>
          }
        >
          <IconsTab
            recent={recent}
            current={value?.type === "icon" ? value : null}
            onPick={onPick}
          />
        </Suspense>
      </TabsPanel>
      <TabsPanel value="upload">
        <UploadTab recent={recent} onPick={onPick} />
      </TabsPanel>
    </Tabs>
  );
}

function EmojiTab({
  member,
  recent,
  onPick,
}: {
  member: string;
  recent: IconSpec[];
  onPick: (emoji: string) => void;
}) {
  const [query, setQuery] = useState("");
  const [tone, setTone] = useState(() => readTone(member));
  const q = query.trim();
  const sections = useMemo<GridSection<string>[]>(() => {
    if (q)
      return [
        { id: "results", label: "", cells: searchEmoji(EMOJI, q).map((e) => withTone(e, tone)) },
      ];
    const recentEmoji = recent.filter((r) => r.type === "emoji").map((r) => r.value);
    return [
      { id: "recent", label: t("icons.recent"), icon: Clock, cells: recentEmoji },
      ...EMOJI.map(([group, list]) => ({
        id: group,
        label: t(`icons.g_${group}` as MessageKey),
        icon: GROUP_ICONS[group],
        cells: list.map((e) => withTone(e, tone)),
      })),
    ];
  }, [q, tone, recent]);
  const labels = useMemo(() => {
    const m = new Map<string, string>();
    for (const [, list] of EMOJI)
      for (const e of list) {
        m.set(e[0], e[1]);
        for (const s of e[3] ?? []) m.set(s, e[1]);
      }
    return m;
  }, []);
  const random = () => {
    const pool = q
      ? sections[0].cells
      : EMOJI.flatMap(([, list]) => list.map((e) => withTone(e, tone)));
    if (pool.length) onPick(pool[Math.floor(Math.random() * pool.length)]);
  };
  return (
    <IconGrid
      label={t("icons.emoji")}
      sections={sections}
      query={query}
      onQuery={setQuery}
      bar={!q}
      cellKey={(e) => e}
      cellLabel={(e) => labels.get(e) ?? e}
      renderCell={(e) => <EmojiImg emoji={e} size={24} />}
      onPick={onPick}
      tools={
        <>
          <Button variant="outline" size="icon" aria-label={t("icons.random")} onClick={random}>
            <Shuffle aria-hidden />
          </Button>
          <SkinTone
            tone={tone}
            onTone={(n) => {
              setTone(n);
              writeTone(member, n);
            }}
          />
        </>
      }
    />
  );
}

const HAND: EmojiRow = ["✋", "raised hand", "", ["✋🏻", "✋🏼", "✋🏽", "✋🏾", "✋🏿"]];

function SkinTone({ tone, onTone }: { tone: number; onTone: (tone: number) => void }) {
  const [open, setOpen] = useState(false);
  return (
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger
        render={
          <Button
            variant="outline"
            size="icon"
            aria-label={`${t("icons.skin_tone")}: ${t(`icons.tone_${tone}` as MessageKey)}`}
          />
        }
      >
        <EmojiImg emoji={withTone(HAND, tone)} size={18} single />
      </PopoverTrigger>
      <PopoverPopup
        align="end"
        className="[&_[data-slot=popover-viewport]]:p-1"
        aria-label={t("icons.skin_tone")}
      >
        <div className="flex gap-0.5">
          {[0, 1, 2, 3, 4, 5].map((n) => (
            <Button
              key={n}
              variant="ghost"
              size="icon"
              aria-label={t(`icons.tone_${n}` as MessageKey)}
              aria-pressed={n === tone}
              className={cn(n === tone && "bg-accent")}
              onClick={() => {
                onTone(n);
                setOpen(false);
              }}
            >
              <EmojiImg emoji={withTone(HAND, n)} size={20} single />
            </Button>
          ))}
        </div>
      </PopoverPopup>
    </Popover>
  );
}

export function EmojiImg({
  emoji,
  size,
  single,
}: {
  emoji: string;
  size: number;
  /** one emoji outside the grid: its own file, not its group's chunk */
  single?: boolean;
}) {
  const chunked = useSyncExternalStore(SVGS.subscribe, () => SVGS.get(emoji));
  const url = single ? null : chunked;
  useEffect(() => {
    if (url === undefined) SVGS.ensure(emoji);
  }, [emoji, url]);
  if (url === undefined)
    return <span aria-hidden style={{ width: size, height: size }} className="shrink-0" />;
  return (
    <img
      alt=""
      aria-hidden
      draggable={false}
      decoding="async"
      src={url ?? emojiSrc(emoji)}
      width={size}
      height={size}
      className="pointer-events-none shrink-0 select-none"
    />
  );
}
