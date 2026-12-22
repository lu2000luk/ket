// The one "are you sure" (DESIGN.md "Destructive actions"): names what happens and to what, and `typed` asks for the
// name when it cannot be undone. An `onConfirm` that returns a promise keeps the dialog open with a busy button until
// it settles; a rejection leaves it open for another try (the caller's own error toast says why).
import { type ReactNode, useId, useState } from "react";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { t } from "@/lib/i18n";

export function ConfirmDialog({
  open,
  onOpenChange,
  title,
  description,
  confirmLabel,
  onConfirm,
  pending,
  destructive = true,
  typed,
  extra,
  disabled = false,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: ReactNode;
  confirmLabel?: string;
  onConfirm: () => unknown;
  pending?: boolean;
  destructive?: boolean;
  typed?: string;
  /** a field the action takes (a reason), above the typed confirmation */
  extra?: ReactNode;
  /** something `extra` asks for is missing */
  disabled?: boolean;
}) {
  const [text, setText] = useState("");
  const [busy, setBusy] = useState(false);
  const typedId = useId();
  const close = () => {
    setText("");
    onOpenChange(false);
  };
  const confirm = () => {
    const r = onConfirm();
    if (!(r instanceof Promise)) return close();
    setBusy(true);
    void r.then(close, () => {}).finally(() => setBusy(false));
  };
  return (
    <AlertDialog
      open={open}
      onOpenChange={(o) => {
        if (busy) return;
        setText("");
        onOpenChange(o);
      }}
    >
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle className="[overflow-wrap:anywhere]">{title}</AlertDialogTitle>
          <AlertDialogDescription>{description}</AlertDialogDescription>
        </AlertDialogHeader>
        {extra && <div className="px-5 pb-2">{extra}</div>}
        {typed && (
          <div className="flex flex-col gap-2 px-5 pb-3">
            <label htmlFor={typedId} className="text-body">
              {t("settings.type_to_confirm", { text: typed })}
            </label>
            <Input
              id={typedId}
              value={text}
              autoComplete="off"
              className="font-mono"
              onChange={(e) => setText(e.target.value)}
            />
          </div>
        )}
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" disabled={busy} />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant={destructive ? "destructive" : "default"}
            loading={pending || busy}
            disabled={disabled || (typed !== undefined && text !== typed)}
            onClick={confirm}
          >
            {confirmLabel ?? t("common.confirm")}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}
