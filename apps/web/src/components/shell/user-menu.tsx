import { useNavigate } from "@tanstack/react-router";
import { Keyboard, LogOut, UserRound } from "lucide-react";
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
  MenuTrigger,
} from "@/components/ui/menu";
import { t } from "@/lib/i18n";
import type { Me } from "@/lib/session";
import { getTheme, setTheme, type Theme } from "@/lib/theme";
import { cn } from "@/lib/utils";

// code points, not UTF-16 units, so "😀 Ada" does not render a lone surrogate; "?" when nothing is left
export const initials = (me: Pick<Me, "member">) =>
  (me.member.name || me.member.email)
    .split(/[\s@.]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((s) => Array.from(s)[0].toUpperCase())
    .join("") || "?";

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
  return (
    // the sidebar's theme button may have changed the theme since the last open
    <Menu onOpenChange={(open) => open && setThemeState(getTheme())}>
      <MenuTrigger
        className={cn(
          "flex h-8 min-w-0 flex-1 items-center gap-2 rounded-md px-1.5 text-start outline-none hover:bg-sidebar-accent/70 focus-visible:ring-2 focus-visible:ring-sidebar-ring data-popup-open:bg-sidebar-accent/70",
          rail && "size-8 flex-none justify-center px-0",
        )}
        aria-label={t("user.menu", { name: me.member.email })}
      >
        <Avatar className="size-6 text-[10px]">
          <AvatarFallback>{initials(me)}</AvatarFallback>
        </Avatar>
        {!rail && (
          <span className="min-w-0 flex-1 truncate font-medium text-foreground">
            {me.member.name || me.member.email}
          </span>
        )}
      </MenuTrigger>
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
          </MenuItem>
        </MenuGroup>
        <MenuSeparator />
        <MenuRadioGroup
          value={theme}
          onValueChange={(v: Theme) => {
            setTheme(v);
            setThemeState(v);
          }}
        >
          <MenuGroupLabel>{t("appearance.theme")}</MenuGroupLabel>
          <MenuRadioItem value="light">{t("appearance.light")}</MenuRadioItem>
          <MenuRadioItem value="dark">{t("appearance.dark")}</MenuRadioItem>
          <MenuRadioItem value="system">{t("appearance.system")}</MenuRadioItem>
        </MenuRadioGroup>
        <MenuSeparator />
        <MenuItem onClick={() => void navigate({ to: "/logout" })}>
          <LogOut aria-hidden />
          {t("user.logout")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}
