// The new flag dialog (05 §2): name, type and the optional fields. The flags page opens the new flag; a picker
// (the experiment wizard) passes `onCreated` and selects it instead, keeping its own state.
import { useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { useScope } from "@/components/scripts/parts";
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
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { defaultVariants, FLAG_KEY, parseIds, VALUE_TYPES, type ValueType } from "@/lib/flags";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { Choice } from "./choice";

const slug = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9_.-]+/g, "-")
    .replace(/^[^a-z0-9]+/, "")
    .replace(/-+$/, "")
    .slice(0, 100);

export function CreateFlagDialog({
  open,
  onOpenChange,
  onCreated,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  /** instead of opening the new flag, with its key */
  onCreated?: (key: string) => void;
}) {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [keyEdited, setKeyEdited] = useState(false);
  const [type, setType] = useState<ValueType>("boolean");
  const [description, setDescription] = useState("");
  const [members, setMembers] = useState("small\nmedium\nlarge");
  const [permanent, setPermanent] = useState(false);
  const [clientVisible, setClientVisible] = useState(true);

  const create = useOpMutation<{ key: string }>("flags.create", {
    onSuccess: (f) => {
      onOpenChange(false);
      toast.success(t("flags.created", { key: f.key }));
      if (onCreated) return onCreated(f.key);
      void navigate({
        href: `/${org.slug}/${project.slug}/${env.slug}/flags/${encodeURIComponent(f.key)}`,
      });
    },
  });
  const enumValues = parseIds(members);
  const effectiveKey = keyEdited ? key : slug(name);
  // A name that derives no valid key (e.g. "日本語") opens the Key field so the disabled Create has a visible cause.
  const keyInvalid = name.trim() !== "" && !FLAG_KEY.test(effectiveKey);
  const ok =
    name.trim() !== "" && FLAG_KEY.test(effectiveKey) && (type !== "enum" || enumValues.length > 0);

  function submit() {
    const variants = defaultVariants(type, enumValues);
    create.mutate({
      project_id: project.id,
      key: effectiveKey,
      name: name.trim(),
      value_type: type,
      ...(description ? { description } : {}),
      ...(variants ? { variants } : {}),
      ...(type === "enum" ? { enum_values: enumValues } : {}),
      lifecycle: permanent ? "permanent" : "temporary",
      client_visible: clientVisible,
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("flags.new")}</DialogTitle>
          <DialogDescription>{t("flags.new_body")}</DialogDescription>
        </DialogHeader>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok) submit();
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("flags.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} autoFocus />
              {!keyEdited && effectiveKey !== "" && (
                <FieldDescription className="font-mono">{effectiveKey}</FieldDescription>
              )}
            </Field>
            <Field>
              <FieldLabel>{t("flags.type")}</FieldLabel>
              <Choice
                label={t("flags.type")}
                value={type}
                options={VALUE_TYPES.map((v) => [v, t(`flags.type_${v}` as MessageKey)])}
                onChange={setType}
                iconOf={kindIcon}
              />
              {/* the other types say it in their name */}
              {type === "json" && <FieldDescription>{t("flags.type_json_help")}</FieldDescription>}
            </Field>
            {type === "enum" && (
              <Field>
                <FieldLabel>{t("flags.enum_members")}</FieldLabel>
                <Textarea
                  className="font-mono"
                  rows={3}
                  value={members}
                  onChange={(e) => setMembers(e.target.value)}
                />
                <FieldDescription>{t("flags.enum_members_help")}</FieldDescription>
              </Field>
            )}
            <OptionalFields>
              <OptionalField label={t("flags.key")} set={keyInvalid}>
                <Field>
                  <FieldLabel>{t("flags.key")}</FieldLabel>
                  <Input
                    className="font-mono"
                    value={effectiveKey}
                    aria-invalid={keyInvalid || undefined}
                    onChange={(e) => {
                      setKeyEdited(true);
                      setKey(e.target.value);
                    }}
                  />
                  <FieldDescription>{t("flags.key_help")}</FieldDescription>
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.description")}>
                <Field>
                  <FieldLabel>{t("flags.description")}</FieldLabel>
                  <Textarea
                    rows={2}
                    value={description}
                    onChange={(e) => setDescription(e.target.value)}
                  />
                </Field>
              </OptionalField>
              <OptionalField label={t("flags.permanent_flag")} onOpen={() => setPermanent(true)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={permanent} onCheckedChange={setPermanent} />
                  {t("flags.permanent_flag")}
                </Label>
              </OptionalField>
              <OptionalField label={t("flags.server_only")} onOpen={() => setClientVisible(false)}>
                <Label className="flex items-center gap-2">
                  <Switch checked={clientVisible} onCheckedChange={setClientVisible} />
                  {t("flags.client_visible")}
                </Label>
              </OptionalField>
            </OptionalFields>
            {create.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(create.error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("flags.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
