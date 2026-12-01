// The clickable entity icon of a detail page's title (owner item 3n, like Notion's page icon): a 40 square left of
// the title showing the icon (or the entity's own icon, muted, when there is none), opening the icon picker. The
// picker body is a lazy chunk (emoji data, Lucide set). The pick shows at once and rolls back when the save fails.
import { useLocation, useRouteContext } from "@tanstack/react-router";
import { lazy, Suspense, useContext, useEffect, useState } from "react";
import { PageIcon } from "@/components/page";
import { Button } from "@/components/ui/button";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Spinner } from "@/components/ui/spinner";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { EntityIcon, type EntityKind, type IconInput, type IconSpec, iconOf } from "./entity-icon";
import { rememberIcon } from "./picker-model";

const Panel = lazy(() => import("./icon-picker-panel"));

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
  // the pick being saved: shown at once, dropped when the save lands (or fails)
  const [pending, setPending] = useState<{ icon: IconSpec | null } | null>(null);
  const shown = pending ? pending.icon : (icon ?? null);

  const publish = useContext(PageIcon);
  const path = useLocation({ select: (l) => l.pathname });
  const key = JSON.stringify(shown);
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed by the icon's JSON
  useEffect(() => {
    publish?.({ path, icon: shown });
  }, [publish, key, path]);
  useEffect(() => () => publish?.(null), [publish]);

  const save = (input: IconInput | null) => {
    setOpen(false);
    const optimistic = input && "data" in input ? (icon ?? null) : (input as IconSpec | null);
    setPending({ icon: optimistic });
    onChange(input).then(
      (out) => {
        const stored = iconOf((out as { icon?: unknown } | undefined)?.icon) ?? optimistic;
        if (stored && input) rememberIcon(member, stored);
        setPending(null);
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
    <Popover open={open} onOpenChange={setOpen}>
      <PopoverTrigger
        render={
          <Button
            variant="ghost"
            size="icon-xl"
            aria-label={shown ? t("icons.change") : t("icons.add")}
            className="shrink-0"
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
        <Suspense
          fallback={
            <div className="flex h-[25rem] items-center justify-center">
              <Spinner className="text-muted-foreground" />
            </div>
          }
        >
          <Panel value={shown} member={member} onPick={save} onRemove={() => save(null)} />
        </Suspense>
      </PopoverPopup>
    </Popover>
  );
}
