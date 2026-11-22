import { useNavigate } from "@tanstack/react-router";
import { Keyboard, LogOut, UserRound } from "lucide-react";
import { useState } from "react";
import { Avatar, AvatarFallback } from "@/components/ui/avatar";
import { Button } from "@/components/ui/button";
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

// code points, not UTF-16 units, so "😀 Ada" does not render a lone surrogate; "?" when nothing is left
export const initials = (me: Pick<Me, "member">) =>
  (me.member.name || me.member.email)
    .split(/[\s@.]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((s) => Array.from(s)[0].toUpperCase())
    .join("") || "?";

export function UserMenu({ me, onShortcuts }: { me: Me; onShortcuts: () => void }) {
  const navigate = useNavigate();
  const [theme, setThemeState] = useState<Theme>(getTheme);
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant="ghost"
            size="icon"
            aria-label={t("user.menu", { name: me.member.email })}
          />
        }
      >
        <Avatar className="size-7">
          <AvatarFallback>{initials(me)}</AvatarFallback>
        </Avatar>
      </MenuTrigger>
      <MenuPopup align="end" className="w-56">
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
