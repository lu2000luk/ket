// The one "are you sure" (DESIGN.md "Destructive actions"): names what happens and to what, and `typed` asks for the
// name when it cannot be undone. An `onConfirm` that returns a promise keeps the dialog open with a busy button until
// it settles; a rejection leaves it open for another try (the caller's own error toast says why). `keepOpen`: the
// caller closes it when its mutation succeeded, and passes its `pending` and `error` to show here.
import { type ReactNode, useEffect, useId, useState } from "react";
import { ErrorFix, type FixHandlers } from "@/components/error-fix";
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
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { t } from "@/lib/i18n";

export function ConfirmDialog({
  open,
  onOpenChange,
  title,
  description,
  confirmLabel,
  cancelLabel,
  onConfirm,
  pending,
  keepOpen = false,
  error,
  fixes,
  destructive = true,
  typed,
  check,
  extra,
  disabled = false,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description: ReactNode;
  /** the verb of the action, never "Confirm" */
  confirmLabel: string;
  cancelLabel?: string;
  onConfirm: () => unknown;
  pending?: boolean;
  /** the caller closes the dialog */
  keepOpen?: boolean;
  error?: unknown;
  fixes?: FixHandlers;
  destructive?: boolean;
  /** the name to type first: irreversible and large */
  typed?: string;
  /** a box to tick first, with this label (production) */
  check?: string;
  /** a field the action takes (a reason), above the typed confirmation */
  extra?: ReactNode;
  /** something `extra` asks for is missing */
  disabled?: boolean;
}) {
  const [text, setText] = useState("");
  const [ok, setOk] = useState(false);
  const [running, setBusy] = useState(false);
  const busy = running || !!pending;
  const ready =
    !disabled && (typed === undefined || text === typed) && (check === undefined || ok);
  const typedId = useId();
  useEffect(() => {
    if (!open) return;
    setText("");
    setOk(false);
  }, [open]);
  const close = () => onOpenChange(false);
  const confirm = () => {
    const r = onConfirm();
    if (!(r instanceof Promise)) return keepOpen ? undefined : close();
    setBusy(true);
    void r.then(close, () => {}).finally(() => setBusy(false));
  };
  return (
    <AlertDialog
      open={open}
      onOpenChange={(o) => {
        if (!busy) onOpenChange(o);
      }}
    >
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle className="[overflow-wrap:anywhere]">{title}</AlertDialogTitle>
          <AlertDialogDescription className="[overflow-wrap:anywhere]">
            {description}
          </AlertDialogDescription>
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
              onKeyDown={(e) => {
                if (e.key === "Enter" && ready && !busy) confirm();
              }}
            />
          </div>
        )}
        {check && (
          // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
          <label className="mx-5 mb-3 flex cursor-pointer items-center gap-2 text-body">
            <Checkbox checked={ok} onCheckedChange={(v) => setOk(v === true)} />
            {check}
          </label>
        )}
        <ErrorFix error={error} fixes={fixes} className="px-5 pb-3" />
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" disabled={busy} />}>
            {cancelLabel ?? t("common.cancel")}
          </AlertDialogClose>
          <Button
            variant={destructive ? "destructive" : "default"}
            loading={busy}
            disabled={!ready}
            onClick={confirm}
          >
            {confirmLabel}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}
