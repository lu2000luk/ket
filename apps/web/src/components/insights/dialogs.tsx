// Dialogs of the insight pages: save (name, description), save users as a cohort (`cohorts.create_from_insight`)
// and a confirm for destructive actions (delete, clear the cache).
import { type FormEvent, useEffect, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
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
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";
import { ChoiceField } from "./fields";
import type { CohortChoice } from "./result-view";

export function SaveDialog({
  open,
  title,
  name: initialName,
  description: initialDescription,
  onClose,
  onSave,
}: {
  open: boolean;
  title: string;
  name: string;
  description: string;
  onClose: () => void;
  onSave: (v: { name: string; description: string }) => Promise<unknown>;
}) {
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    setBusy(true);
    setError(null);
    try {
      await onSave({
        name: String(f.get("name") ?? "").trim(),
        description: String(f.get("description") ?? ""),
      });
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{title}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("insights.name")}</FieldLabel>
              <Input name="name" defaultValue={initialName} required maxLength={200} autoFocus />
            </Field>
            <OptionalFields>
              <OptionalField label={t("insights.description")} set={initialDescription !== ""}>
                <Field>
                  <FieldLabel>{t("insights.description")}</FieldLabel>
                  <Textarea
                    name="description"
                    rows={2}
                    defaultValue={initialDescription}
                    maxLength={1000}
                  />
                </Field>
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <Button variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={busy}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

export function CohortDialog({
  choices,
  onClose,
  onCreate,
}: {
  choices: CohortChoice[] | null;
  onClose: () => void;
  onCreate: (v: { name: string; select: Record<string, unknown> }) => Promise<unknown>;
}) {
  const [pick, setPick] = useState("0");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const list = choices ?? [];
  const chosen = list[Number(pick)] ?? list[0];
  // the parent closes the dialog after a success: start the next one at the first choice
  useEffect(() => {
    if (!choices) setPick("0");
  }, [choices]);

  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    if (!chosen) return;
    setBusy(true);
    setError(null);
    try {
      await onCreate({
        name: String(new FormData(e.currentTarget).get("name") ?? "").trim(),
        select: chosen.select,
      });
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog
      open={!!choices}
      onOpenChange={(o) => {
        if (!o) {
          setPick("0");
          onClose();
        }
      }}
    >
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("cohort.title")}</DialogTitle>
            <DialogDescription>{t("cohort.body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            {list.length > 1 ? (
              <ChoiceField
                label={t("cohort.users")}
                value={pick}
                options={list.map((c, i) => ({ value: String(i), label: c.label }))}
                onChange={setPick}
              />
            ) : (
              <p className="text-sm">{chosen?.label}</p>
            )}
            <Field>
              <FieldLabel>{t("cohort.name")}</FieldLabel>
              <Input
                key={pick}
                name="name"
                defaultValue={chosen?.label}
                required
                maxLength={200}
                autoFocus
              />
            </Field>
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <Button variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" loading={busy}>
              {t("cohort.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

export function ConfirmDialog({
  open,
  title,
  body,
  action,
  onClose,
  onConfirm,
}: {
  open: boolean;
  title: string;
  body: string;
  action: string;
  onClose: () => void;
  onConfirm: () => void;
}) {
  return (
    <AlertDialog open={open} onOpenChange={(o) => !o && onClose()}>
      <AlertDialogPopup>
        <AlertDialogHeader>
          <AlertDialogTitle>{title}</AlertDialogTitle>
          <AlertDialogDescription>{body}</AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogClose render={<Button variant="outline" />}>
            {t("common.cancel")}
          </AlertDialogClose>
          <Button variant="destructive" onClick={onConfirm}>
            {action}
          </Button>
        </AlertDialogFooter>
      </AlertDialogPopup>
    </AlertDialog>
  );
}
