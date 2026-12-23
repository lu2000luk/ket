// The tabs of the request page builder (22 §16.1): the documents offered, what is asked, how the address is confirmed
// and matched, the texts, limits against abuse, and who signs for us and hears about requests. Languages, look, origins
// and captcha are those of the data request form builder.
import { Link } from "@tanstack/react-router";
import { FileText, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import {
  Block,
  ItemRow,
  LocaleText,
  moveActions,
  Num,
  Toggle,
} from "@/components/compliance/dsr-form/kit";
import {
  Captcha,
  Installs,
  Origins,
  useInstalls,
  withKept,
} from "@/components/compliance/dsr-form/settings-panels";
import { Languages } from "@/components/compliance/dsr-form/texts-panel";
import { useMembers } from "@/components/feedback/parts";
import { EmptyState } from "@/components/states";
import { ActionItems, type ActionList, ActionMenu } from "@/components/ui/action-menu";
import { Alert, AlertAction, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Textarea } from "@/components/ui/textarea";
import { Row, Segmented } from "@/components/widgets/look-editor";
import { moveItem, useReorder } from "@/components/widgets/reorder";
import { useOpQuery } from "@/lib/api";
import { type DataRequestForm, freeKey, type Preview } from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { type LegalTemplate, lg, type TemplateDetail } from "@/lib/legal";
import {
  COMPANY_FIELDS,
  CUSTOM_KINDS,
  type CustomField,
  MAIN_TEXTS,
  type PageDocument,
  type PagePartProps,
  type PagePreview,
  type Rule,
  withContent,
} from "@/lib/legal-page";
import { useLegal, useLegalSettings, useTemplates } from "./parts";

const remove = (onSelect: () => void) => ({
  id: "remove",
  label: t("lgb.remove"),
  icon: <Trash2 aria-hidden />,
  destructive: true as const,
  // a draft change: Discard brings it back
  confirm: "undo" as const,
  onSelect,
});

export function DocumentsPanel({ page, set, locale }: PagePartProps) {
  const docs = page.documents;
  const save = (next: PageDocument[]) => set("documents", next);
  const reorder = useReorder(docs, save);
  const q = useTemplates({ audience: "customer" });
  const templates = q.data?.templates ?? [];
  const byKey = (k: string) => templates.find((x) => x.key === k || x.id === k);
  const [added, setAdded] = useState<string | null>(null);
  const main = page.locales[0] ?? "en";
  const free = templates.filter(
    (x) => !docs.some((d) => d.template === x.key || d.template === x.id),
  );
  return (
    <Block
      title={t("lgb.tab_documents")}
      flush
      actions={
        <Picker
          size="sm"
          className="w-44"
          label={t("lgb.add_document")}
          placeholder={t("lgb.add_document")}
          disabled={free.length === 0}
          options={free.map((x) => ({ value: x.key, label: x.name, hint: lg("type", x.type) }))}
          value={null}
          onChange={(template) => {
            if (!template) return;
            setAdded(template);
            save([...docs, { template, label: {}, help: {}, approval: "review", vars: null }]);
          }}
        />
      }
    >
      {docs.length === 0 && (
        <EmptyState icon={<FileText aria-hidden />} title={t("lgb.no_documents")} level={2} />
      )}
      <ul data-reorder="">
        {docs.map((d, i) => {
          const template = byKey(d.template);
          const name = d.label[locale] || d.label[main] || template?.name || d.template;
          const change = (v: Partial<PageDocument>) =>
            save(docs.map((x, n) => (n === i ? { ...x, ...v } : x)));
          const actions: ActionList = [
            {
              id: "auto",
              label: t("lgb.auto"),
              checked: d.approval === "auto",
              onSelect: () => change({ approval: d.approval === "auto" ? "review" : "auto" }),
            },
            "separator",
            ...moveActions(i, docs.length, (a, b) => save(moveItem(docs, a, b))),
            remove(() => save(docs.filter((_, n) => n !== i))),
          ];
          return (
            <ItemRow
              key={d.template}
              reorder={reorder}
              index={i}
              name={name}
              // a built-in template is named after its type
              hint={
                template && lg("type", template.type) !== template.name
                  ? lg("type", template.type)
                  : undefined
              }
              defaultOpen={added === d.template}
              end={
                <span className="flex items-center gap-1">
                  {d.approval === "auto" && <Badge variant="outline">{t("lgb.auto_short")}</Badge>}
                  <ActionMenu size="icon-sm" actions={actions} />
                </span>
              }
              actions={actions}
            >
              <DocumentForm d={d} template={template} change={change} locale={locale} main={main} />
            </ItemRow>
          );
        })}
      </ul>
      {reorder.status}
    </Block>
  );
}

function DocumentForm({
  d,
  template,
  change,
  locale,
  main,
}: {
  d: PageDocument;
  template: LegalTemplate | undefined;
  change: (v: Partial<PageDocument>) => void;
  locale: string;
  main: string;
}) {
  const { pid } = useLegal();
  const q = useOpQuery<TemplateDetail>(
    "legal_templates.get",
    { project_id: pid, id: d.template },
    { staleTime: 60_000 },
  );
  // only a customer knows what is marked public; what is marked for the counterparty may be asked too
  const asked = Object.entries(q.data?.content.filled_by ?? {}).filter(([, by]) => by !== "owner");
  const shown = d.vars ?? asked.filter(([, by]) => by === "public").map(([k]) => k);
  const props = q.data?.content.vars_schema.properties ?? {};
  return (
    <>
      <LocaleText
        label={t("dsrf.label")}
        texts={d.label}
        locale={locale}
        placeholder={d.label[main] || template?.name || d.template}
        onChange={(label) => change({ label })}
      />
      <LocaleText
        label={t("dsrf.help")}
        texts={d.help}
        locale={locale}
        rows={2}
        max={1000}
        onChange={(help) => change({ help })}
      />
      <Row label={t("lgb.approval")}>
        <Segmented
          label={t("lgb.approval")}
          value={d.approval}
          options={[
            ["review", t("lgb.review")],
            ["auto", t("lgb.auto_short")],
          ]}
          onChange={(approval) => change({ approval })}
        />
      </Row>
      {(asked.length > 0 || shown.length > 0) && (
        <Field>
          <FieldLabel>{t("lgb.asks")}</FieldLabel>
          <Picker
            multiple
            max={50}
            label={t("lgb.asks")}
            placeholder={t("lgb.asks_nothing")}
            options={[...new Set([...shown, ...asked.map(([k]) => k)])].map((k) => ({
              value: k,
              label: props[k]?.description || k.replace(/_/g, " "),
              hint: k,
            }))}
            value={shown}
            onChange={(vars) => change({ vars })}
          />
        </Field>
      )}
    </>
  );
}

export function FieldsPanel({ page, set, locale }: PagePartProps) {
  const fields = page.custom_fields;
  const save = (next: CustomField[]) => set("custom_fields", next);
  const reorder = useReorder(fields, save);
  const [added, setAdded] = useState<string | null>(null);
  const main = page.locales[0] ?? "en";
  const add = (kind: CustomField["kind"]) => {
    const key = freeKey(
      kind,
      fields.map((f) => f.key),
    );
    setAdded(key);
    save([
      ...fields,
      {
        key,
        kind,
        label: { [main]: t(`lgb.k_${kind}` as MessageKey) },
        help: {},
        required: false,
        options: kind === "select" ? [t("dsrf.first_choice")] : [],
      },
    ]);
  };
  return (
    <>
      <Block title={t("lgb.company")}>
        {COMPANY_FIELDS.map((k) => (
          <div key={k} className="flex min-h-8 flex-wrap items-center justify-between gap-2">
            <span className="text-body">
              {k === "signatory_title" ? t("lgb.signatory_title") : lg("co", k)}
            </span>
            <Segmented<Rule>
              label={k === "signatory_title" ? t("lgb.signatory_title") : lg("co", k)}
              value={page.fields[k]}
              options={[
                ["required", t("dsrf.required")],
                ["optional", t("lgb.optional")],
                ["off", t("lgb.off")],
              ]}
              onChange={(v) => set("fields", { ...page.fields, [k]: v })}
            />
          </div>
        ))}
      </Block>
      <Block
        title={t("lgb.questions")}
        flush
        actions={
          <Menu>
            <MenuTrigger
              render={
                <Button type="button" variant="outline" size="sm" disabled={fields.length >= 30} />
              }
            >
              <Plus aria-hidden />
              {t("dsrf.add_field")}
            </MenuTrigger>
            <MenuPopup align="end">
              <ActionItems
                actions={CUSTOM_KINDS.map((k) => ({
                  id: k,
                  label: t(`lgb.k_${k}` as MessageKey),
                  onSelect: () => add(k),
                }))}
                run={(a) => void a.onSelect?.()}
              />
            </MenuPopup>
          </Menu>
        }
      >
        {fields.length === 0 && <EmptyState title={t("lgb.no_questions")} level={2} />}
        <ul data-reorder="">
          {fields.map((f, i) => {
            const name = f.label[locale] || f.label[main] || f.key;
            const change = (v: Partial<CustomField>) =>
              save(fields.map((x, n) => (n === i ? { ...x, ...v } : x)));
            const actions: ActionList = [
              {
                id: "required",
                label: t("dsrf.required"),
                checked: f.required,
                onSelect: () => change({ required: !f.required }),
              },
              "separator",
              ...moveActions(i, fields.length, (a, b) => save(moveItem(fields, a, b))),
              remove(() => save(fields.filter((_, n) => n !== i))),
            ];
            return (
              <ItemRow
                key={f.key}
                reorder={reorder}
                index={i}
                name={name}
                hint={t(`lgb.k_${f.kind}` as MessageKey)}
                defaultOpen={added === f.key}
                end={
                  <span className="flex items-center gap-1">
                    {f.required && <Badge variant="outline">{t("dsrf.required")}</Badge>}
                    <ActionMenu size="icon-sm" actions={actions} />
                  </span>
                }
                actions={actions}
              >
                <LocaleText
                  label={t("dsrf.label")}
                  texts={f.label}
                  locale={locale}
                  placeholder={f.label[main]}
                  onChange={(label) => change({ label })}
                />
                <LocaleText
                  label={t("dsrf.help")}
                  texts={f.help}
                  locale={locale}
                  rows={2}
                  max={1000}
                  onChange={(help) => change({ help })}
                />
                {f.kind === "select" && (
                  <Field>
                    <FieldLabel>{t("lgb.choices")}</FieldLabel>
                    <Lines
                      value={f.options}
                      max={50}
                      onChange={(options) => options.length > 0 && change({ options })}
                    />
                  </Field>
                )}
                <Toggle
                  label={t("dsrf.required")}
                  checked={f.required}
                  onChange={(required) => change({ required })}
                />
              </ItemRow>
            );
          })}
        </ul>
        {reorder.status}
      </Block>
    </>
  );
}

const linesOf = (text: string, max: number) =>
  [...new Set(text.split(/[\n,]/).map((x) => x.trim()))].filter(Boolean).slice(0, max);

/** A list, one per line; what is typed stays as typed until it is left. */
function Lines({
  value,
  max,
  mono,
  placeholder,
  onChange,
}: {
  value: string[];
  max: number;
  mono?: boolean;
  placeholder?: string;
  onChange: (list: string[]) => void;
}) {
  const [text, setText] = useState<string | null>(null);
  return (
    <Textarea
      rows={3}
      className={mono ? "font-mono text-mono" : undefined}
      placeholder={placeholder}
      value={text ?? value.join("\n")}
      onChange={(e) => {
        setText(e.target.value);
        onChange(linesOf(e.target.value, max));
      }}
      onBlur={() => setText(null)}
    />
  );
}

export function VerificationPanel({ page, set }: PagePartProps) {
  const v = page.verification;
  const change = (x: Partial<typeof v>) => set("verification", { ...v, ...x });
  return (
    <>
      <Block title={t("dsrf.tab_verification")} bare>
        <Row label={t("dsrf.confirm_by")}>
          <Segmented
            label={t("dsrf.confirm_by")}
            value={v.email}
            options={[
              ["link", t("dsrf.email_link")],
              ["code", t("dsrf.email_code")],
            ]}
            onChange={(email) => change({ email })}
          />
        </Row>
        <div className="grid items-end gap-4 sm:grid-cols-2">
          <Num
            label={t("dsrf.link_ttl")}
            unit={t("dsrf.hours")}
            scale={60}
            min={10}
            max={10_080}
            value={v.link_ttl_min}
            onChange={(link_ttl_min) => change({ link_ttl_min })}
          />
          <Num
            label={t("dsrf.code_ttl")}
            unit={t("dsrf.minutes")}
            min={5}
            max={1440}
            value={v.code_ttl_min}
            onChange={(code_ttl_min) => change({ code_ttl_min })}
          />
          <Num
            label={t("dsrf.code_attempts")}
            min={1}
            max={20}
            value={v.code_attempts}
            onChange={(code_attempts) => change({ code_attempts })}
          />
          <Num
            label={t("dsrf.expires")}
            unit={t("dsrf.days_unit")}
            min={1}
            max={90}
            value={v.expires_days}
            onChange={(expires_days) => change({ expires_days })}
          />
        </div>
      </Block>
      <Block title={t("lgb.matching")}>
        <Toggle
          label={t("lgb.require_domain")}
          hint={t("lgb.require_domain_hint")}
          checked={v.require_domain_match}
          onChange={(require_domain_match) => change({ require_domain_match })}
        />
        <Field>
          <FieldLabel>{t("lgb.domains")}</FieldLabel>
          <Lines
            mono
            max={1000}
            placeholder={"acme.com\nglobex.com"}
            value={v.allowed_domains}
            onChange={(d) => change({ allowed_domains: d.map((x) => x.toLowerCase()) })}
          />
        </Field>
        <div className="flex flex-wrap gap-4">
          <Field className="min-w-48 flex-1">
            <FieldLabel>{t("lgb.group_type")}</FieldLabel>
            <Input
              className="font-mono"
              maxLength={64}
              placeholder="company"
              value={v.group_type ?? ""}
              onChange={(e) => change({ group_type: e.target.value.trim() || null })}
            />
          </Field>
          {v.group_type && (
            <Field className="min-w-48 flex-1">
              <FieldLabel>{t("lgb.group_property")}</FieldLabel>
              <Input
                className="font-mono"
                maxLength={200}
                placeholder="domain"
                value={v.group_property}
                onChange={(e) => change({ group_property: e.target.value.trim() })}
                onBlur={() => !v.group_property && change({ group_property: "domain" })}
              />
            </Field>
          )}
        </div>
      </Block>
    </>
  );
}

export function TextsPanel({
  page,
  set,
  locale,
  onLocale,
  preview,
}: PagePartProps & { onLocale: (locale: string) => void; preview: PagePreview | undefined }) {
  const own = page.content[locale] ?? {};
  const defaults = preview?.strings ?? {};
  const [find, setFind] = useState("");
  const input = (key: string, name?: string) => {
    const long = (defaults[key]?.length ?? 0) > 60 || key.endsWith("_mail");
    const props = {
      value: own[key] ?? "",
      // without an own text the page shows this one
      placeholder: defaults[key],
      maxLength: 5000,
      lang: locale,
      onChange: (e: { target: { value: string } }) =>
        set("content", withContent(page.content, locale, key, e.target.value)),
    };
    return (
      <Field key={key}>
        <FieldLabel
          className={name ? undefined : "font-mono font-normal text-mono text-muted-foreground"}
        >
          {name ?? key}
        </FieldLabel>
        {long ? <Textarea rows={key.endsWith("_mail") ? 5 : 2} {...props} /> : <Input {...props} />}
      </Field>
    );
  };
  const q = find.trim().toLowerCase();
  const others = Object.keys(defaults)
    .filter((k) => !(MAIN_TEXTS as readonly string[]).includes(k))
    .filter((k) => !q || k.includes(q) || defaults[k].toLowerCase().includes(q))
    .sort();
  return (
    <>
      <Languages
        form={page as unknown as DataRequestForm}
        set={set as never}
        locale={locale}
        onLocale={onLocale}
        preview={preview as Preview | undefined}
      />
      <Block title={t("dsrf.page_texts")}>
        {MAIN_TEXTS.map((k) => input(k, t(`lgb.x_${k}` as MessageKey)))}
        <Disclosure title={t("dsrf.more_texts")} panelClassName="flex flex-col gap-4 pt-3">
          <Input
            type="search"
            aria-label={t("dsrf.find_text")}
            placeholder={t("dsrf.find_text")}
            value={find}
            onChange={(e) => setFind(e.target.value)}
          />
          {others.map((k) => input(k))}
        </Disclosure>
      </Block>
    </>
  );
}

export function ProtectionPanel({ page, set }: PagePartProps) {
  const { org, project } = useLegal();
  const p = page.protection;
  const change = (x: Partial<typeof p>) => set("protection", { ...p, ...x });
  const rate = (label: string, key: keyof typeof p.rate, max: number) => (
    <Num
      key={key}
      label={label}
      min={1}
      max={max}
      value={p.rate[key]}
      onChange={(n) => change({ rate: { ...p.rate, [key]: n } })}
    />
  );
  return (
    <>
      <Origins
        origins={p.allowed_origins}
        onChange={(allowed_origins) => change({ allowed_origins })}
      />
      <Captcha
        captcha={p.captcha}
        onChange={(captcha) => change({ captcha })}
        orgId={org.id}
        projectId={project.id}
      />
      <Block title={t("dsrf.limits")}>
        <div className="grid items-end gap-4 sm:grid-cols-2">
          {rate(t("dsrf.ip_per_hour"), "ip_per_hour", 10_000)}
          {rate(t("dsrf.ip_per_day"), "ip_per_day", 100_000)}
          {rate(t("lgb.page_per_hour"), "page_per_hour", 1_000_000)}
          {rate(t("lgb.address_open"), "address_open", 1000)}
          {rate(t("lgb.emails_per_request"), "emails_per_request", 100)}
          {rate(t("dsrf.emails_per_address_day"), "emails_per_address_day", 1000)}
          <Num
            label={t("dsrf.min_fill_s")}
            unit={t("dsrf.seconds")}
            min={0}
            max={60}
            value={p.min_fill_s}
            onChange={(min_fill_s) => change({ min_fill_s })}
          />
          <Num
            label={t("lgb.form_ttl")}
            unit={t("dsrf.hours")}
            scale={3600}
            min={300}
            max={604_800}
            value={p.form_ttl_s}
            onChange={(form_ttl_s) => change({ form_ttl_s })}
          />
          <Num
            label={t("lgb.retention")}
            unit={t("dsrf.days_unit")}
            min={1}
            max={3650}
            value={p.retention_days}
            onChange={(retention_days) => change({ retention_days })}
          />
        </div>
      </Block>
    </>
  );
}

export function DeliveryPanel({ page, set }: PagePartProps) {
  const { org, project, params } = useLegal();
  const s = page.signing;
  const change = (x: Partial<typeof s>) => set("signing", { ...s, ...x });
  const settings = useLegalSettings().data;
  const members = useMembers(org.id);
  const authorities = settings?.signing_authorities ?? [];
  const auto = (settings?.stored_signatures ?? [])
    .filter((x) => x.auto_countersign)
    .map((x) => x.member_id);
  const people = withKept(s.countersign === "auto" ? auto : authorities, s.member_id);
  const installs = useInstalls(org.id, project.id, { capability: "notification_channel" });
  const all = [...new Set([...installs.names, ...page.notify])];
  return (
    <>
      <Block title={t("lgb.signing")}>
        <Row label={t("lge.provider")}>
          <Segmented
            label={t("lge.provider")}
            value={s.provider}
            options={[
              ["ket", "Ket"],
              ["default", t("lgb.provider_default")],
            ]}
            onChange={(provider) =>
              change({ provider, ...(provider !== "ket" && { countersign: "manual" as const }) })
            }
          />
        </Row>
        {s.provider === "ket" && (
          <Row label={t("lgb.countersign")}>
            <Segmented
              label={t("lgb.countersign")}
              value={s.countersign}
              options={[
                ["manual", t("lgb.countersign_manual")],
                ["auto", t("lgb.countersign_auto")],
              ]}
              onChange={(countersign) =>
                change({
                  countersign,
                  // someone without a stored signature cannot sign by themselves
                  ...(countersign === "auto" &&
                    s.member_id &&
                    !auto.includes(s.member_id) && { member_id: null }),
                })
              }
            />
          </Row>
        )}
        <Field>
          <FieldLabel>{t("lgb.signs_for_us")}</FieldLabel>
          <Picker
            label={t("lgb.signs_for_us")}
            placeholder={t("lgb.first_authority")}
            options={[
              { value: "", label: t("lgb.first_authority") },
              ...people.map((id) => ({
                value: id,
                label: members.get(id)?.name || members.get(id)?.email || id,
              })),
            ]}
            value={s.member_id ?? ""}
            onChange={(id) => change({ member_id: id || null })}
          />
        </Field>
        {settings && people.length === 0 && (
          <Alert variant="warning">
            <AlertDescription>
              {s.countersign === "auto" ? t("lgb.no_auto") : t("lgb.no_authority")}
            </AlertDescription>
            <AlertAction>
              <Button
                size="xs"
                variant="outline"
                render={<Link to="/$org/$project/$env/compliance/legal/settings" params={params} />}
              >
                {t("lgb.to_settings")}
              </Button>
            </AlertAction>
          </Alert>
        )}
        <Num
          label={t("lgb.sign_within")}
          unit={t("dsrf.days_unit")}
          min={1}
          max={180}
          value={s.expiry_days ?? Number(settings?.signing.expiry_days ?? 30)}
          onChange={(expiry_days) => change({ expiry_days })}
        />
      </Block>
      <Block title={t("dsrf.notify")}>
        <Picker
          multiple
          label={t("dsrf.notify")}
          placeholder={t("dsrf.notify_none")}
          disabled={all.length === 0}
          options={all.map((c) => ({ value: c, label: c }))}
          value={page.notify}
          onChange={(notify) => set("notify", notify)}
        />
        <Installs of={installs} />
      </Block>
    </>
  );
}
