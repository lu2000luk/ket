// The "Annotations" toggle of a dashboard and an insight (22 §22): on, off, or some kinds, kept in `?annotations=` so a
// link shows what its sender saw. The same menu adds one and leads to the list and the settings.
import { Link } from "@tanstack/react-router";
import { List, MessageSquarePlus, MessageSquareText, Settings } from "lucide-react";
import { useUrlSearch } from "@/components/filter-bar";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuLinkItem,
  MenuPopup,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { KINDS, kindIcon, kindLabelKey, shownParam, shows, toggleKind } from "@/lib/annotations";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { envBaseOf } from "./actions";
import { useAnnotationsHere } from "./context";

export function AnnotationsToggle({ size = "icon" }: { size?: "icon" | "icon-sm" }) {
  const here = useAnnotationsHere();
  const { set } = useUrlSearch();
  if (!here) return null;
  const { shown } = here;
  const base = envBaseOf(here);
  const label =
    shown === "all"
      ? t("ann.toggle")
      : shown === "off"
        ? t("ann.toggle_off")
        : t("ann.toggle_some", { n: shown.length, total: KINDS.length });
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant={size === "icon" ? "outline" : "ghost"}
            size={size}
            aria-label={label}
            title={label}
          />
        }
      >
        <MessageSquareText
          aria-hidden
          className={cn(
            "transition-opacity duration-150",
            shown === "off" && "opacity-40",
            typeof shown === "object" && "text-brand",
          )}
        />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuCheckboxItem
          checked={shown !== "off"}
          closeOnClick={false}
          onCheckedChange={(on: boolean) => set({ annotations: on ? undefined : "off" })}
        >
          {t("ann.show")}
        </MenuCheckboxItem>
        <MenuSeparator />
        <MenuGroup>
          <MenuGroupLabel>{t("ann.kinds")}</MenuGroupLabel>
          {KINDS.map((k) => {
            const Icon = kindIcon(k);
            return (
              <MenuCheckboxItem
                key={k}
                checked={shows(shown, k)}
                closeOnClick={false}
                onCheckedChange={() => set({ annotations: shownParam(toggleKind(shown, k)) })}
              >
                <span className="flex items-center gap-2">
                  <Icon aria-hidden className="size-4 text-muted-foreground" />
                  {t(kindLabelKey(k))}
                </span>
              </MenuCheckboxItem>
            );
          })}
        </MenuGroup>
        <MenuSeparator />
        {here.canWrite && (
          <MenuItem onClick={() => here.write()}>
            <MessageSquarePlus aria-hidden />
            {t("ann.add_ellipsis")}
          </MenuItem>
        )}
        <MenuLinkItem render={<Link to={`${base}/annotations` as "/"} />}>
          <List aria-hidden />
          {t("ann.all")}
        </MenuLinkItem>
        <MenuLinkItem render={<Link to={`${base}/settings/annotations` as "/"} />}>
          <Settings aria-hidden />
          {t("ann.settings")}
        </MenuLinkItem>
      </MenuPopup>
    </Menu>
  );
}
