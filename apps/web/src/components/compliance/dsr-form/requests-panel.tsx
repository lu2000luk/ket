// The "Requests" tab of the builder (14 §15): the request types in order with their own texts, places, email check and
// automatic start, then where people live: how it is asked, notes per place and own deadlines.
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { moveItem, useReorder } from "@/components/widgets/reorder";
import {
  DSR_TYPES,
  dsrLabel,
  dsrOptions,
  JURISDICTIONS,
  type PartProps,
  type RequestType,
} from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { Block, ItemRow, LocaleText, moveActions, Toggle } from "./kit";

const OPT_OUTS = ["opt_out_sale", "limit_sensitive"];

export function RequestsPanel({
  form,
  set,
  locale,
  defaults,
}: PartProps & { defaults: Record<string, string> }) {
  const stored = form.request_types;
  // a form made by the API may leave types out: they are shown as not offered
  const types: RequestType[] = [
    ...stored,
    ...DSR_TYPES.filter((x) => !stored.some((s) => s.type === x)).map((type) => ({
      type,
      enabled: false,
      auto_create: type !== "erase" && type !== "rectify",
    })),
  ];
  const save = (next: RequestType[]) => set("request_types", next);
  const change = (type: string, v: Partial<RequestType>) =>
    save(types.map((x) => (x.type === type ? { ...x, ...v } : x)));
  const reorder = useReorder(types, save);
  const modes = {
    link: "dsrf.email_link",
    code: "dsrf.email_code",
    off: "dsrf.email_off",
  } as const;
  const formMode = t(modes[form.verification.email as keyof typeof modes] ?? modes.link);

  return (
    <>
      <Block title={t("dsrf.types")} flush>
        <ul data-reorder="">
          {types.map((x, i) => {
            const name = dsrLabel("t", x.type);
            return (
              <ItemRow
                key={x.type}
                reorder={reorder}
                index={i}
                name={name}
                dim={!x.enabled}
                end={
                  <Switch
                    checked={!!x.enabled}
                    onCheckedChange={(enabled) => change(x.type, { enabled })}
                    aria-label={t("dsrf.offer", { name })}
                  />
                }
                actions={[
                  {
                    id: "offer",
                    label: t("dsrf.offer", { name }),
                    checked: !!x.enabled,
                    onSelect: () => change(x.type, { enabled: !x.enabled }),
                  },
                  "separator",
                  ...moveActions(i, types.length, (a, b) => save(moveItem(types, a, b))),
                ]}
              >
                <LocaleText
                  label={t("dsrf.label")}
                  texts={x.label}
                  locale={locale}
                  placeholder={defaults[`type.${x.type}`]}
                  onChange={(label) => change(x.type, { label })}
                />
                <LocaleText
                  label={t("dsrf.help")}
                  texts={x.help}
                  locale={locale}
                  rows={2}
                  max={2000}
                  onChange={(help) => change(x.type, { help })}
                />
                <div className="flex flex-wrap gap-4">
                  <Field className="min-w-48 flex-1">
                    <FieldLabel>{t("dsrf.where")}</FieldLabel>
                    <Picker
                      multiple
                      label={t("dsrf.where")}
                      placeholder={t("dsrf.everywhere")}
                      options={dsrOptions("j", JURISDICTIONS)}
                      value={x.jurisdictions ?? []}
                      onChange={(v) =>
                        change(x.type, {
                          // unset, an opt-out is offered in the US only: everywhere has to be said
                          jurisdictions: v.length
                            ? v
                            : OPT_OUTS.includes(x.type)
                              ? [...JURISDICTIONS]
                              : null,
                        })
                      }
                    />
                  </Field>
                  <Field className="min-w-48 flex-1">
                    <FieldLabel>{t("dsrf.email_check")}</FieldLabel>
                    <Choice
                      className="w-full"
                      label={t("dsrf.email_check")}
                      value={x.email ?? (x.type === "opt_out_sale" ? "off" : "")}
                      options={[
                        ...(x.type === "opt_out_sale"
                          ? []
                          : [{ value: "", label: t("dsrf.email_default", { mode: formMode }) }]),
                        { value: "link", label: t("dsrf.email_link") },
                        { value: "code", label: t("dsrf.email_code") },
                        { value: "off", label: t("dsrf.email_off") },
                      ]}
                      onChange={(v) => change(x.type, { email: v || null })}
                    />
                  </Field>
                </div>
                {x.type !== "manual" && x.type !== "appeal" && (
                  <Toggle
                    label={t("dsrf.auto")}
                    checked={!!x.auto_create}
                    onChange={(auto_create) => change(x.type, { auto_create })}
                  />
                )}
                {x.type === "erase" && x.auto_create && (
                  <Alert variant="warning">
                    <AlertDescription>{t("dsrf.auto_erase")}</AlertDescription>
                  </Alert>
                )}
              </ItemRow>
            );
          })}
        </ul>
        {reorder.status}
      </Block>
      <Places form={form} set={set} locale={locale} />
    </>
  );
}

function Places({ form, set, locale }: PartProps) {
  const j = form.jurisdictions;
  const change = (v: Partial<typeof j>) => set("jurisdictions", { ...j, ...v });
  const shown = j.selector === "fixed" ? [j.fixed ?? "gdpr"] : j.enabled;
  const [picked, setPicked] = useState("");
  const note = shown.includes(picked) ? picked : (shown[0] ?? "gdpr");
  return (
    <Block title={t("dsrf.where_live")}>
      <div className="flex flex-wrap gap-4">
        <Field className="min-w-48 flex-1">
          <FieldLabel>{t("dsrf.selector")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("dsrf.selector")}
            value={j.selector}
            options={[
              { value: "geo", label: t("dsrf.sel_geo") },
              { value: "ask", label: t("dsrf.sel_ask") },
              { value: "fixed", label: t("dsrf.sel_fixed") },
            ]}
            onChange={(selector) =>
              change({ selector, ...(selector === "fixed" && !j.fixed ? { fixed: "gdpr" } : {}) })
            }
          />
        </Field>
        <Field className="min-w-48 flex-1">
          <FieldLabel>
            {j.selector === "fixed" ? t("dsr.jurisdiction") : t("dsrf.sel_enabled")}
          </FieldLabel>
          {j.selector === "fixed" ? (
            <Choice
              className="w-full"
              label={t("dsr.jurisdiction")}
              value={j.fixed ?? "gdpr"}
              options={dsrOptions("j", JURISDICTIONS)}
              onChange={(fixed) => change({ fixed })}
            />
          ) : (
            <Picker
              multiple
              label={t("dsrf.sel_enabled")}
              options={dsrOptions("j", JURISDICTIONS)}
              value={j.enabled}
              // one place has to stay
              onChange={(v) =>
                v.length && change({ enabled: JURISDICTIONS.filter((x) => v.includes(x)) })
              }
            />
          )}
        </Field>
      </div>
      <div className="flex flex-col gap-2">
        <div className="flex flex-wrap items-center gap-2 text-body">
          <span className="font-medium">{t("dsrf.jnote_for")}</span>
          <Choice
            size="sm"
            label={t("dsrf.jnote_for")}
            value={note}
            options={shown.map((v) => ({
              value: v,
              label: j.notes[v]?.[locale] ? `${dsrLabel("j", v)} •` : dsrLabel("j", v),
            }))}
            onChange={setPicked}
          />
        </div>
        <LocaleTextBare
          key={note}
          label={t("dsrf.jnote", { name: dsrLabel("j", note) })}
          value={j.notes[note]?.[locale] ?? ""}
          onChange={(text) => {
            const { [locale]: _, ...rest } = j.notes[note] ?? {};
            change({ notes: { ...j.notes, [note]: text ? { ...rest, [locale]: text } : rest } });
          }}
        />
      </div>
      <Deadlines form={form} set={set} locale={locale} />
    </Block>
  );
}

function LocaleTextBare({
  label,
  value,
  onChange,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
}) {
  return (
    <Textarea
      rows={3}
      aria-label={label}
      maxLength={20000}
      value={value}
      placeholder="Markdown"
      onChange={(e) => onChange(e.target.value)}
    />
  );
}

function Deadlines({ form, set }: PartProps) {
  const j = form.jurisdictions;
  const rows = Object.entries(j.deadlines).flatMap(([type, by]) =>
    Object.entries(by).map(([place, d]) => ({ type, place, ...d })),
  );
  const save = (next: typeof rows) => {
    const deadlines: typeof j.deadlines = {};
    for (const { type, place, days, business } of next)
      deadlines[type] = {
        ...deadlines[type],
        [place]: { days, ...(business ? { business } : {}) },
      };
    set("jurisdictions", { ...j, deadlines });
  };
  // the first pair without a deadline
  const free = DSR_TYPES.flatMap((type) => JURISDICTIONS.map((place) => ({ type, place }))).find(
    (p) => !rows.some((r) => r.type === p.type && r.place === p.place),
  );
  return (
    <fieldset className="flex min-w-0 flex-col gap-2">
      <legend className="mb-2 font-medium text-body">{t("dsrf.deadlines")}</legend>
      {rows.map((r, i) => {
        const taken = (type: string, place: string) =>
          rows.some((o, n) => n !== i && o.type === type && o.place === place);
        const change = (v: Partial<typeof r>) =>
          save(rows.map((o, n) => (n === i ? { ...o, ...v } : o)));
        return (
          <div key={`${r.type}.${r.place}`} className="flex flex-wrap items-center gap-2">
            <Choice
              size="sm"
              label={t("dsr.type")}
              value={r.type}
              options={dsrOptions(
                "t",
                DSR_TYPES.filter((x) => !taken(x, r.place)),
              )}
              onChange={(type) => change({ type })}
            />
            <Choice
              size="sm"
              label={t("dsr.jurisdiction")}
              value={r.place}
              options={dsrOptions(
                "j",
                JURISDICTIONS.filter((x) => !taken(r.type, x)),
              )}
              onChange={(place) => change({ place })}
            />
            <Input
              type="number"
              size="sm"
              className="w-20"
              aria-label={t("dsrf.days")}
              min={1}
              max={365}
              // kept as typed; only a whole number of days is taken over
              defaultValue={r.days}
              onChange={(e) => {
                const days = Number(e.target.value);
                if (Number.isInteger(days) && days >= 1 && days <= 365) change({ days });
              }}
            />
            {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox inside is the control */}
            <label className="flex items-center gap-2 text-body">
              <Checkbox
                checked={!!r.business}
                onCheckedChange={(on) => change({ business: on === true })}
              />
              {t("dsrf.business")}
            </label>
            <Button
              type="button"
              variant="ghost"
              size="icon-sm"
              className="ms-auto"
              aria-label={t("dsrf.remove_deadline")}
              onClick={() => save(rows.filter((_, n) => n !== i))}
            >
              <Trash2 aria-hidden />
            </Button>
          </div>
        );
      })}
      {free && (
        <div>
          <Button
            type="button"
            variant="outline"
            size="sm"
            onClick={() => save([...rows, { ...free, days: 30 }])}
          >
            <Plus aria-hidden />
            {t("dsrf.deadline_add")}
          </Button>
        </div>
      )}
    </fieldset>
  );
}
