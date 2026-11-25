import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Kbd, KbdGroup } from "@/components/ui/kbd";
import { t } from "@/lib/i18n";
import { NAV_ITEMS } from "@/lib/nav";
import { isMac } from "./hotkeys";

export function ShortcutSheet({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const rows: [string[], string][] = [
    [[isMac() ? "⌘" : "Ctrl", "K"], t("palette.title")],
    [["?"], t("shortcuts.title")],
    [["["], t("shell.toggle_sidebar")],
    [["J", "K"], t("shortcuts.rows")],
    [["G", "H"], t("nav.overview")],
    ...NAV_ITEMS.filter((i) => i.key).map((i): [string[], string] => [
      ["G", (i.key ?? "").toUpperCase()],
      t(i.label),
    ]),
  ];
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle>{t("shortcuts.title")}</DialogTitle>
          <DialogDescription>{t("shortcuts.body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel>
          <dl className="grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 text-sm">
            {rows.map(([keys, label]) => (
              <div key={label} className="contents">
                <dt>
                  <KbdGroup>
                    {keys.map((k) => (
                      <Kbd key={k}>{k}</Kbd>
                    ))}
                  </KbdGroup>
                </dt>
                <dd>{label}</dd>
              </div>
            ))}
          </dl>
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}
