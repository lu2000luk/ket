// The dialogs of a legal template's name: a new one (with a starting text for its type and who signs it) and a copy.
// The key follows the name until it is typed.
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { useLegal } from "@/components/legal/parts";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  AUDIENCES,
  DOC_TYPES,
  type LegalTemplate,
  lgOptions,
  slugged,
  starter,
  type TemplateDetail,
} from "@/lib/legal";

export type NewTemplate = { copy?: Pick<LegalTemplate, "id" | "name"> };

export function NewTemplateDialog({
  value,
  onClose,
  onCreated,
}: {
  value: NewTemplate | null;
  onClose: () => void;
  onCreated: (t: TemplateDetail) => void;
}) {
  const [last, setLast] = useState(value);
  if (value && value !== last) setLast(value);
  const shown = value ?? last;
  return (
    <Dialog open={!!value} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{shown?.copy ? t("lgt.duplicate") : t("lgt.new")}</DialogTitle>
        </DialogHeader>
        <Form key={`${shown?.copy?.id}-${!!value}`} copy={shown?.copy} onCreated={onCreated} />
      </DialogPopup>
    </Dialog>
  );
}

function Form({
  copy,
  onCreated,
}: {
  copy?: NewTemplate["copy"];
  onCreated: (t: TemplateDetail) => void;
}) {
  const { pid } = useLegal();
  const [name, setName] = useState(copy ? t("lgt.copy_name", { name: copy.name }) : "");
  const [typed, setKey] = useState<string | null>(null);
  const [type, setType] = useState("dpa");
  const [audience, setAudience] = useState("customer");
  const key = typed ?? slugged(name);
  const create = useOpMutation<TemplateDetail>(
    copy ? "legal_templates.duplicate" : "legal_templates.create",
    { onSuccess: onCreated },
  );
  const ok = /^[a-z0-9][a-z0-9_-]{0,63}$/.test(key);
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!name.trim() || !ok) return;
    create.mutate({
      project_id: pid,
      key,
      name: name.trim(),
      ...(copy
        ? { id: copy.id }
        : { type, audience, content: starter(type, audience, name.trim()) }),
    });
  };
  return (
    <form onSubmit={submit}>
      <DialogPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("lgp.name")}</FieldLabel>
          <Input
            autoFocus
            required
            maxLength={120}
            value={name}
            placeholder={t("lgt.name_example")}
            onChange={(e) => setName(e.target.value)}
          />
        </Field>
        <Field>
          <FieldLabel>{t("lgt.key")}</FieldLabel>
          <Input
            className="font-mono"
            maxLength={64}
            value={key}
            aria-invalid={(key !== "" && !ok) || undefined}
            onChange={(e) => setKey(e.target.value.toLowerCase())}
          />
          <FieldDescription className="min-h-4">
            {key !== "" && !ok ? t("lgt.key_bad") : null}
          </FieldDescription>
        </Field>
        {!copy && (
          <div className="grid grid-cols-2 gap-4">
            <Field>
              <FieldLabel>{t("lgd.type")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("lgd.type")}
                value={type}
                options={lgOptions("type", DOC_TYPES)}
                onChange={(v) => {
                  setType(v);
                  if (["privacy_policy", "cookie_policy", "terms", "subprocessors"].includes(v))
                    setAudience("public");
                  else if (v === "ropa") setAudience("own");
                  else setAudience("customer");
                }}
              />
            </Field>
            <Field>
              <FieldLabel>{t("lg.audience")}</FieldLabel>
              <Choice
                className="w-full"
                label={t("lg.audience")}
                value={audience}
                options={lgOptions("aud", AUDIENCES)}
                onChange={setAudience}
              />
            </Field>
          </div>
        )}
        <ErrorFix error={create.error} />
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </DialogClose>
        <Button type="submit" loading={create.isPending} disabled={!name.trim() || !ok}>
          {copy ? t("lgt.duplicate") : t("lgp.create")}
        </Button>
      </DialogFooter>
    </form>
  );
}
