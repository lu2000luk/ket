// The "Fields" tab of the builder (14 §15): who is asking (one field per identifier) and the questions, in the order of
// the page, each with its texts, the request types it belongs to, its choices and the property a correction sets.
import { Copy, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { EmptyState } from "@/components/states";
import { ActionItems, type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { moveItem, useReorder } from "@/components/widgets/reorder";
import {
  ANSWER_KINDS,
  DSR_TYPES,
  dsrLabel,
  dsrOptions,
  type FormField,
  freeKey,
  IDENTITY_KINDS,
  type PartProps,
  withText,
} from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { Block, ItemRow, LocaleText, moveActions, Toggle } from "./kit";

const isIdentity = (kind: string) => (IDENTITY_KINDS as readonly string[]).includes(kind);
const isSelect = (kind: string) => kind === "select" || kind === "multi_select";

export function FieldsPanel({
  form,
  set,
  locale,
  defaults,
}: PartProps & { defaults: Record<string, string> }) {
  const fields = form.fields;
  const [added, setAdded] = useState<string | null>(null);
  const save = (next: FormField[]) => set("fields", next);
  const reorder = useReorder(fields, save);
  const keys = fields.map((f) => f.key);
  const main = form.locales[0] ?? "en";
  const nameOf = (f: FormField) =>
    f.label?.[locale] ||
    f.label?.[main] ||
    defaults[`field.${f.key}`] ||
    dsrLabel("k", f.kind) ||
    f.key;

  const add = (kind: string) => {
    const key = isIdentity(kind) ? kind : freeKey(kind === "file" ? "document" : kind, keys);
    setAdded(key);
    save([
      ...fields,
      {
        key,
        kind,
        required: kind === "email",
        ...(isIdentity(kind) ? {} : { label: { [main]: dsrLabel("k", kind) } }),
        ...(isSelect(kind)
          ? { options: [{ value: "a", label: { [main]: t("dsrf.first_choice") } }] }
          : {}),
      },
    ]);
  };
  const kinds: ActionList = [
    { heading: t("dsrf.add_identity") },
    ...IDENTITY_KINDS.map((k) => ({
      id: k,
      label: dsrLabel("k", k),
      disabled: keys.includes(k),
      onSelect: () => add(k),
    })),
    { heading: t("dsrf.add_answer") },
    ...ANSWER_KINDS.map((k) => ({ id: k, label: dsrLabel("k", k), onSelect: () => add(k) })),
  ];
  const addMenu = (
    <Menu>
      <MenuTrigger render={<Button type="button" variant="outline" size="sm" />}>
        <Plus aria-hidden />
        {t("dsrf.add_field")}
      </MenuTrigger>
      <MenuPopup align="end">
        <ActionItems actions={kinds} run={(a) => void a.onSelect?.()} />
      </MenuPopup>
    </Menu>
  );

  return (
    <Block title={t("dsrf.tab_fields")} flush actions={addMenu}>
      {fields.length === 0 && <EmptyState title={t("dsrf.no_fields")} level={2} />}
      <ul data-reorder="">
        {fields.map((f, i) => {
          const name = nameOf(f);
          const change = (v: Partial<FormField>) =>
            save(fields.map((x, n) => (n === i ? { ...x, ...v } : x)));
          const actions: ActionList = [
            {
              id: "required",
              label: t("dsrf.required"),
              checked: !!f.required,
              onSelect: () => change({ required: !f.required }),
            },
            !isIdentity(f.kind) && {
              id: "duplicate",
              label: t("dsrf.duplicate"),
              icon: <Copy aria-hidden />,
              onSelect: () => {
                const key = freeKey(f.key, keys);
                setAdded(key);
                save([...fields.slice(0, i + 1), { ...f, key }, ...fields.slice(i + 1)]);
              },
            },
            "separator",
            ...moveActions(i, fields.length, (a, b) => save(moveItem(fields, a, b))),
            {
              id: "remove",
              label: t("dsrf.remove_field"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              // a draft change: Discard brings it back
              confirm: "undo",
              onSelect: () => save(fields.filter((_, n) => n !== i)),
            },
          ];
          return (
            <ItemRow
              key={f.key}
              reorder={reorder}
              index={i}
              name={name}
              hint={name === dsrLabel("k", f.kind) ? undefined : dsrLabel("k", f.kind)}
              defaultOpen={added === f.key}
              end={
                <span className="flex items-center gap-1">
                  {f.required && <Badge variant="outline">{t("dsrf.required")}</Badge>}
                  <ActionMenu size="icon-sm" actions={actions} />
                </span>
              }
              actions={actions}
            >
              <FieldForm
                f={f}
                change={change}
                locale={locale}
                main={main}
                placeholder={defaults[`field.${f.key}`]}
              />
            </ItemRow>
          );
        })}
      </ul>
      {reorder.status}
    </Block>
  );
}

function FieldForm({
  f,
  change,
  locale,
  main,
  placeholder,
}: {
  f: FormField;
  change: (v: Partial<FormField>) => void;
  locale: string;
  main: string;
  placeholder?: string;
}) {
  return (
    <>
      <LocaleText
        label={t("dsrf.label")}
        texts={f.label}
        locale={locale}
        placeholder={f.label?.[main] || placeholder}
        onChange={(label) => change({ label })}
      />
      <LocaleText
        label={t("dsrf.help")}
        texts={f.help}
        locale={locale}
        rows={2}
        max={2000}
        onChange={(help) => change({ help })}
      />
      {isSelect(f.kind) && <Options f={f} change={change} locale={locale} main={main} />}
      <Toggle
        label={t("dsrf.required")}
        checked={!!f.required}
        onChange={(required) => change({ required })}
      />
      <div className="flex flex-wrap gap-4">
        <Field className="min-w-48 flex-1">
          <FieldLabel>{t("dsrf.asked_for")}</FieldLabel>
          <Picker
            multiple
            label={t("dsrf.asked_for")}
            placeholder={t("dsrf.all_types")}
            options={dsrOptions("t", DSR_TYPES)}
            value={f.types ?? []}
            onChange={(types) => change({ types: types.length ? types : null })}
          />
        </Field>
        {!isIdentity(f.kind) && f.kind !== "file" && (
          <Field className="min-w-48 flex-1">
            <FieldLabel>{t("dsrf.maps_to")}</FieldLabel>
            <Input
              className="font-mono"
              value={f.maps_to ?? ""}
              maxLength={200}
              placeholder={t("dsrf.maps_to_placeholder")}
              onChange={(e) => change({ maps_to: e.target.value.trim() || null })}
            />
          </Field>
        )}
      </div>
    </>
  );
}

function Options({
  f,
  change,
  locale,
  main,
}: {
  f: FormField;
  change: (v: Partial<FormField>) => void;
  locale: string;
  main: string;
}) {
  const options = f.options ?? [];
  const save = (next: typeof options) => change({ options: next });
  return (
    <fieldset className="flex min-w-0 flex-col gap-2">
      <legend className="mb-2 font-medium text-body">{t("dsrf.choices")}</legend>
      {options.map((o, i) => {
        const name = o.label?.[locale] || o.label?.[main] || o.value;
        const edit = (v: Partial<(typeof options)[number]>) =>
          save(options.map((x, n) => (n === i ? { ...x, ...v } : x)));
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: a choice has no id, and its value is being typed
          <div key={i} className="flex items-center gap-2">
            <div className="flex min-w-0 flex-1 flex-wrap gap-2">
              <Input
                className="min-w-48 flex-1"
                aria-label={t("dsrf.label")}
                value={o.label?.[locale] ?? ""}
                placeholder={o.label?.[main] || o.value}
                maxLength={200}
                onChange={(e) => edit({ label: withText(o.label, locale, e.target.value) })}
              />
              <Input
                className="w-32 font-mono"
                aria-label={t("dsrf.choice_value")}
                value={o.value}
                maxLength={200}
                aria-invalid={
                  o.value === "" ||
                  options.some((x, n) => n !== i && x.value === o.value) ||
                  undefined
                }
                onChange={(e) => edit({ value: e.target.value })}
              />
            </div>
            <Button
              type="button"
              variant="ghost"
              size="icon-sm"
              disabled={options.length === 1}
              aria-label={t("dsrf.choice_remove", { name })}
              onClick={() => save(options.filter((_, n) => n !== i))}
            >
              <Trash2 aria-hidden />
            </Button>
          </div>
        );
      })}
      <div>
        <Button
          type="button"
          variant="outline"
          size="sm"
          onClick={() =>
            save([
              ...options,
              {
                value: freeKey(
                  "option",
                  options.map((o) => o.value),
                ),
              },
            ])
          }
        >
          <Plus aria-hidden />
          {t("dsrf.choice_add")}
        </Button>
      </div>
    </fieldset>
  );
}
