// Save the editor's query as a SQL insight (02 §10.9); with a view name it is also a saved SQL view that KetQL
// queries of the project can read by name (KetQL only).
import { useEffect, useState } from "react";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import type { Dialect, Insight } from "@/lib/sql";
import { errorMessage } from "@/lib/toast";

export interface SaveValues {
  name: string;
  description: string;
  view_name: string;
  asNew: boolean;
}

const VIEW_NAME = /^[a-z_][a-z0-9_]{0,62}$/;

export function SaveDialog({
  open,
  onOpenChange,
  current,
  dialect,
  onSave,
  pending,
  error,
}: {
  open: boolean;
  onOpenChange(open: boolean): void;
  current: Insight | null;
  dialect: Dialect;
  onSave(v: SaveValues): void;
  pending: boolean;
  error: unknown;
}) {
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [viewName, setViewName] = useState("");

  useEffect(() => {
    if (!open) return;
    setName(current?.name ?? "");
    setDescription(current?.description ?? "");
    setViewName(current?.view_name ?? "");
  }, [open, current]);

  const viewOk = viewName === "" || VIEW_NAME.test(viewName);
  const valid = name.trim() !== "" && viewOk;
  const submit = (asNew: boolean) =>
    valid &&
    onSave({ name: name.trim(), description: description.trim(), view_name: viewName, asNew });

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            submit(false);
          }}
        >
          <DialogHeader>
            <DialogTitle>{current ? t("sql.save_title_edit") : t("sql.save_title")}</DialogTitle>
            <DialogDescription>{t("sql.save_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("sql.name")}</FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value)}
                maxLength={200}
                required
              />
            </Field>
            <OptionalFields>
              <OptionalField label={t("sql.description")} set={description !== ""}>
                <Field>
                  <FieldLabel>{t("sql.description")}</FieldLabel>
                  <Textarea
                    value={description}
                    onChange={(e) => setDescription(e.target.value)}
                    maxLength={1000}
                    rows={2}
                  />
                </Field>
              </OptionalField>
              {(dialect === "ketql" || viewName !== "") && (
                <OptionalField label={t("sql.view_name")} set={viewName !== ""}>
                  <Field>
                    <FieldLabel>{t("sql.view_name")}</FieldLabel>
                    <Input
                      className="font-mono"
                      value={viewName}
                      onChange={(e) => setViewName(e.target.value)}
                      disabled={dialect !== "ketql"}
                      aria-invalid={!viewOk || undefined}
                      placeholder="active_users"
                    />
                    <FieldDescription>
                      {dialect === "ketql"
                        ? t("sql.view_name_body")
                        : t("sql.view_name_ketql_only")}
                    </FieldDescription>
                    {!viewOk && (
                      <p className="text-destructive-foreground text-sm">
                        {t("sql.view_name_invalid")}
                      </p>
                    )}
                  </Field>
                </OptionalField>
              )}
            </OptionalFields>
            {error != null && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            {current && (
              <Button
                type="button"
                variant="outline"
                disabled={!valid}
                onClick={() => submit(true)}
              >
                {t("sql.save_as_new")}
              </Button>
            )}
            <Button type="submit" disabled={!valid} loading={pending}>
              {t("sql.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
