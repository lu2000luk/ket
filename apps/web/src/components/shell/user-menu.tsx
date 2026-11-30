import { useNavigate } from "@tanstack/react-router";
import { Keyboard, LogOut, Palette, UserRound } from "lucide-react";
import { useState } from "react";
import { Avatar, AvatarFallback } from "@/components/ui/avatar";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuShortcut,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { Tip } from "@/components/ui/tooltip";
import { shortcutText } from "@/lib/actions";
import { t } from "@/lib/i18n";
import { initialsOf, personSeed } from "@/lib/identicon";
import type { Me } from "@/lib/session";
import { activeSlot, applyPreset, getTheme, presetOf, setTheme, type Theme } from "@/lib/theme";
import { PRESETS, type Preset } from "@/lib/theme-derive";
import { cn } from "@/lib/utils";

// code points, not UTF-16 units, so "😀 Ada" does not render a lone surrogate; "?" when nothing is left
export const initials = (me: Pick<Me, "member">) => initialsOf(me.member.name || me.member.email);

/** The member's row at the bottom of the sidebar (avatar and name; the avatar alone in the rail). */
export function UserMenu({
  me,
  onShortcuts,
  rail = false,
}: {
  me: Me;
  onShortcuts: () => void;
  rail?: boolean;
}) {
  const navigate = useNavigate();
  const [theme, setThemeState] = useState<Theme>(getTheme);
  const [preset, setPresetState] = useState(() => presetOf(activeSlot()) ?? "");
  const trigger = (
    <MenuTrigger
      className={cn(
        "flex h-8 min-w-0 flex-1 items-center gap-2 rounded-md ps-[7px] pe-1.5 text-start outline-none hover:bg-sidebar-accent/70 focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent/70",
        rail && "size-8 flex-none justify-center px-0",
      )}
      aria-label={t("user.menu", { name: me.member.email })}
    >
      <Avatar className="size-6 text-[10px]">
        <AvatarFallback seed={personSeed(me.member)} size={24}>
          {initials(me)}
        </AvatarFallback>
      </Avatar>
      {!rail && (
        <span className="min-w-0 flex-1 truncate font-medium text-foreground">
          {me.member.name || me.member.email}
        </span>
      )}
    </MenuTrigger>
  );
  return (
    // the sidebar's theme button (or the appearance page) may have changed the theme since the last open
    <Menu
      onOpenChange={(open) => {
        if (!open) return;
        setThemeState(getTheme());
        setPresetState(presetOf(activeSlot()) ?? "");
      }}
    >
      {rail ? (
        <Tip label={me.member.name || me.member.email} side="right" sideOffset={8}>
          {trigger}
        </Tip>
      ) : (
        trigger
      )}
      <MenuPopup align="start" side={rail ? "right" : "top"} className="w-56">
        <MenuGroup>
          <MenuGroupLabel className="truncate" title={me.member.email}>
            {me.member.email}
          </MenuGroupLabel>
          <MenuItem onClick={() => void navigate({ to: "/account/profile" })}>
            <UserRound aria-hidden />
            {t("account.title")}
          </MenuItem>
          <MenuItem onClick={onShortcuts}>
            <Keyboard aria-hidden />
            {t("shortcuts.title")}
            <MenuShortcut>{shortcutText("shortcuts")}</MenuShortcut>
          </MenuItem>
        </MenuGroup>
        <MenuSeparator />
        <MenuRadioGroup
          value={theme}
          onValueChange={(v: Theme) => {
            setTheme(v);
            setThemeState(v);
            setPresetState(presetOf(activeSlot(v)) ?? "");
          }}
        >
          <MenuGroupLabel>{t("appearance.theme")}</MenuGroupLabel>
          <MenuRadioItem value="light">{t("appearance.light")}</MenuRadioItem>
          <MenuRadioItem value="dark">{t("appearance.dark")}</MenuRadioItem>
          <MenuRadioItem value="system">{t("appearance.system")}</MenuRadioItem>
        </MenuRadioGroup>
        <MenuSub>
          <MenuSubTrigger>
            <Palette aria-hidden />
            {t("appearance.presets")}
          </MenuSubTrigger>
          <MenuSubPopup>
            <MenuRadioGroup
              value={preset}
              onValueChange={(v: Preset) => {
                applyPreset(v);
                setPresetState(v);
                setThemeState(getTheme());
              }}
            >
              {(Object.keys(PRESETS) as Preset[]).map((p) => (
                <MenuRadioItem key={p} value={p}>
                  {t(`appearance.preset_${p}`)}
                </MenuRadioItem>
              ))}
            </MenuRadioGroup>
          </MenuSubPopup>
        </MenuSub>
        <MenuSeparator />
        <MenuItem onClick={() => void navigate({ to: "/logout" })}>
          <LogOut aria-hidden />
          {t("user.logout")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}
