// The clickable entity icon of a detail page's title (owner item 3n, like Notion's page icon): a 40 square left of
// the title showing the icon (or the entity's own icon, muted, when there is none), opening the icon picker. The
// picker body is a lazy chunk (emoji data, Lucide set). The pick shows at once and rolls back when the save fails.
import { useLocation, useRouteContext } from "@tanstack/react-router";
import { useContext, useEffect, useState } from "react";
import { PageIcon } from "@/components/page";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Spinner } from "@/components/ui/spinner";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import {
  EntityIcon,
  type EntityKind,
  type IconInput,
  type IconSpec,
  iconOf,
  imageSrc,
} from "./entity-icon";
import { rememberIcon } from "./picker-model";

// The panel's chunk, held in state rather than through lazy + Suspense: React holds a Suspense boundary's content
// back for ~300 ms after its fallback showed, which would delay every first open
type PanelType = typeof import("./icon-picker-panel")["default"];
const loadPanel = () => import("./icon-picker-panel").then((m) => m.default);

const iconKey = (i: IconSpec | null | undefined) =>
  i ? `${i.type}:${i.value}:${i.color ?? ""}` : "";

/** An upload's base64 as a data URL, its type from the magic bytes (the server sniffs the same way). */
export function dataUrl(base64: string): string {
  const type = base64.startsWith("iVBOR")
    ? "image/png"
    : base64.startsWith("UklGR")
      ? "image/webp"
      : "image/svg+xml";
  return `data:${type};base64,${base64}`;
}

export function EntityIconButton({
  icon,
  kind,
  onChange,
  disabled,
}: {
  icon: IconSpec | null | undefined;
  kind: EntityKind;
  /** saves the icon (the update Op); resolves to the Op output, whose `icon` is what was stored */
  onChange: (icon: IconInput | null) => Promise<unknown>;
  /** read-only: the icon shows, nothing opens */
  disabled?: boolean;
}) {
  const { me } = useRouteContext({ from: "/$org/$project/$env" });
  const member = me.member.id;
  const [open, setOpen] = useState(false);
  const [Panel, setPanel] = useState<PanelType | null>(null);
  // a failed load is tried again on the next hover, focus or open
  const load = () => {
    if (!Panel)
      loadPanel().then(
        (p) => setPanel(() => p),
        () => {},
      );
  };
  // the pick being saved: shown at once (an upload as its local data URL), then the stored icon until the entity's
  // refetch brings a new icon (`saved`), or dropped when the save fails
  const [pending, setPending] = useState<{ icon: IconSpec | null; saved?: boolean } | null>(null);
  const shown = pending ? pending.icon : (icon ?? null);
  const propKey = iconKey(icon);
  // biome-ignore lint/correctness/useExhaustiveDependencies: on a new icon from the entity only
  useEffect(() => {
    setPending((p) => (p?.saved ? null : p));
  }, [propKey]);

  const publish = useContext(PageIcon);
  const path = useLocation({ select: (l) => l.pathname });
  // the sidebar pin keeps its icon in storage: never a local data URL
  const pin = shown?.value.startsWith("data:") ? (icon ?? null) : shown;
  const key = JSON.stringify(pin);
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed by the icon's JSON
  useEffect(() => {
    publish?.({ path, icon: pin });
  }, [publish, key, path]);
  useEffect(() => () => publish?.(null), [publish]);
  // the picker's chunks load soon after the page, so the first open draws at once
  // biome-ignore lint/correctness/useExhaustiveDependencies: once per page, unless read-only
  useEffect(() => {
    if (disabled) return;
    const id = setTimeout(load, 1000);
    return () => clearTimeout(id);
  }, [disabled]);

  const save = (input: IconInput | null) => {
    setOpen(false);
    const optimistic: IconSpec | null =
      input && "data" in input ? { type: "image", value: dataUrl(input.data) } : input;
    setPending({ icon: optimistic });
    onChange(input).then(
      async (out) => {
        const stored = iconOf((out as { icon?: unknown } | undefined)?.icon) ?? optimistic;
        if (stored && input && !stored.value.startsWith("data:")) rememberIcon(member, stored);
        // swap the local copy for the stored file once it is loaded, so the icon never blanks
        if (stored?.type === "image" && stored !== optimistic) {
          const img = new Image();
          img.src = imageSrc(stored.value);
          await img.decode().catch(() => {});
        }
        // the entity's own queries refetch after the Op: keep the stored icon until they bring it
        setPending((p) => (p ? { icon: stored, saved: true } : p));
      },
      (err: unknown) => {
        setPending(null);
        toast.error(err instanceof Error ? err.message : t("icons.saved_error"));
      },
    );
  };

  if (disabled)
    return shown ? (
      <span className="flex size-10 shrink-0 items-center justify-center">
        <EntityIcon icon={shown} size={shown.type === "icon" ? 24 : 32} />
      </span>
    ) : null;

  return (
    <Popover
      open={open}
      onOpenChange={(o) => {
        if (o) load();
        setOpen(o);
      }}
    >
      <PopoverTrigger
        render={
          <Button
            variant="ghost"
            size="icon-xl"
            aria-label={shown ? t("icons.change") : t("icons.add")}
            className="shrink-0"
            // the picker's chunks start loading before the click
            onPointerEnter={load}
            onFocus={load}
          />
        }
      >
        <EntityIcon
          icon={shown}
          kind={kind}
          size={shown ? (shown.type === "icon" ? 24 : 32) : 20}
        />
      </PopoverTrigger>
      <PopoverPopup
        align="start"
        aria-label={t("icons.picker")}
        className="w-[25.5rem] max-w-[calc(100vw-2rem)] [--viewport-inline-padding:0px] [&_[data-slot=popover-viewport]]:py-0"
      >
        {Panel ? (
          <Panel value={shown} member={member} onPick={save} onRemove={() => save(null)} />
        ) : (
          <div className="flex h-[25rem] items-center justify-center">
            <Spinner className="text-muted-foreground" />
          </div>
        )}
      </PopoverPopup>
    </Popover>
  );
}
