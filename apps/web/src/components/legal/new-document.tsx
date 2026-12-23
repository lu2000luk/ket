// A new legal document in a sheet: from a template, with its variables and (for customers) a counterparty that can be
// made in place, or from a PDF somebody else wrote (`legal_documents.create`, `.create_from_pdf`).
import { FileUp, Plus } from "lucide-react";
import { type FormEvent, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { PartyPicker, useLegal, useTemplates } from "@/components/legal/parts";
import { PartySheet } from "@/components/legal/party-sheet";
import { cleanVars, missingVars, type Vars, VarsForm } from "@/components/legal/vars-form";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatBytes } from "@/lib/crashes";
import { t } from "@/lib/i18n";
import {
  DOC_TYPES,
  type LegalDocument,
  lg,
  lgOptions,
  type TemplateDetail,
  toBase64,
} from "@/lib/legal";
import { cn } from "@/lib/utils";

export type NewDocument = { from: "template"; template?: string; party?: string } | { from: "pdf" };

export function NewDocumentSheet({
  value,
  onClose,
  onCreated,
}: {
  value: NewDocument | null;
  onClose: () => void;
  onCreated: (doc: LegalDocument) => void;
}) {
  // the closing sheet keeps its form while it slides out
  const [last, setLast] = useState(value);
  if (value && value !== last) setLast(value);
  const shown = value ?? last;
  return (
    <Sheet open={!!value} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{shown?.from === "pdf" ? t("lgd.upload") : t("lgd.new")}</SheetTitle>
        </SheetHeader>
        {shown?.from === "pdf" ? (
          <FromPdf onCreated={onCreated} />
        ) : (
          shown && <FromTemplate start={shown} onCreated={onCreated} />
        )}
      </SheetPopup>
    </Sheet>
  );
}

function PartyField({
  value,
  onChange,
}: {
  value: string | null;
  onChange: (id: string | null) => void;
}) {
  const { canWrite } = useLegal();
  const [adding, setAdding] = useState(false);
  return (
    <Field>
      <FieldLabel>{t("lg.party")}</FieldLabel>
      <div className="flex w-full gap-2">
        <div className="min-w-0 flex-1">
          <PartyPicker value={value} onChange={onChange} />
        </div>
        {canWrite && (
          <Button type="button" variant="outline" onClick={() => setAdding(true)}>
            <Plus aria-hidden />
            {t("lgd.new_party")}
          </Button>
        )}
      </div>
      <PartySheet open={adding} onOpenChange={setAdding} onSaved={(p) => onChange(p.id)} />
    </Field>
  );
}

function FromTemplate({
  start,
  onCreated,
}: {
  start: Extract<NewDocument, { from: "template" }>;
  onCreated: (doc: LegalDocument) => void;
}) {
  const { pid, env } = useLegal();
  const list = useTemplates();
  const templates = list.data?.templates ?? [];
  const [picked, setTemplate] = useState<string | null>(start.template ?? null);
  const template =
    templates.find((x) => x.key === picked || x.id === picked) ??
    (picked ? undefined : (templates.find((x) => x.type === "dpa") ?? templates[0]));
  const detail = useOpQuery<TemplateDetail>(
    "legal_templates.get",
    { project_id: pid, id: template?.id ?? "", ...(template && { version: template.version }) },
    { enabled: !!template && template.version > 0 },
  );
  const content = detail.data?.content;
  const [party, setParty] = useState<string | null>(start.party ?? null);
  const [title, setTitle] = useState("");
  const [locale, setLocale] = useState("");
  const [dates, setDates] = useState({ effective_at: "", expires_at: "", renewal_days: "" });
  const [vars, setVars] = useState<Vars>({});
  const create = useOpMutation<{ document: LegalDocument }>("legal_documents.create", {
    onSuccess: (r) => onCreated(r.document),
  });
  const forCustomer = template?.audience === "customer";
  const missing = content ? missingVars(content, vars) : [];
  const ready = !!template && template.version > 0 && !!content && (!forCustomer || !!party);
  const submit = (e: FormEvent, render: boolean) => {
    e.preventDefault();
    if (!ready || !template || !content) return;
    create.mutate({
      project_id: pid,
      env_id: env.id,
      template: template.id,
      ...(forCustomer && { party_id: party }),
      ...(title.trim() && { title: title.trim() }),
      ...(locale && { locale }),
      ...(dates.effective_at && { effective_at: dates.effective_at }),
      ...(dates.expires_at && { expires_at: dates.expires_at }),
      ...(dates.renewal_days && { renewal_days: Number(dates.renewal_days) }),
      vars: cleanVars(content, vars),
      render,
    });
  };
  const locales = Object.keys(content?.locales ?? {});
  return (
    <form onSubmit={(e) => submit(e, true)} className="flex min-h-0 flex-1 flex-col">
      <SheetBody className="flex flex-col gap-5">
        <Field>
          <FieldLabel>{t("lg.template")}</FieldLabel>
          <Picker
            label={t("lg.template")}
            placeholder={t("lgd.choose_template")}
            options={templates.map((x) => ({
              value: x.id,
              label: x.name,
              hint: x.version > 0 ? lg("type", x.type) : t("lgt.never_published"),
              disabled: x.version === 0,
            }))}
            value={template?.id ?? null}
            onChange={(id) => {
              setTemplate(id);
              setVars({});
              setLocale("");
            }}
          />
        </Field>
        {forCustomer && <PartyField value={party} onChange={setParty} />}
        {detail.isLoading && <Skeleton className="h-40 w-full" />}
        {content && Object.keys(content.vars_schema.properties ?? {}).length > 0 && (
          <Disclosure
            key={template?.id}
            defaultOpen={missing.length > 0 || Object.keys(vars).length > 0}
            title={
              <span>
                {t("lgd.variables")}
                {missing.length > 0 && (
                  <span className="ms-2 font-normal text-warning-foreground">
                    {t("lgd.vars_missing", { n: missing.length })}
                  </span>
                )}
              </span>
            }
            panelClassName="pt-3"
          >
            <VarsForm content={content} vars={vars} onChange={setVars} />
          </Disclosure>
        )}
        <OptionalFields>
          <OptionalField label={t("lgd.title")} set={title !== ""}>
            <Field>
              <FieldLabel>{t("lgd.title")}</FieldLabel>
              <Input
                maxLength={300}
                value={title}
                placeholder={content?.locales[locale || content.default_locale]?.title}
                onChange={(e) => setTitle(e.target.value)}
              />
            </Field>
          </OptionalField>
          {locales.length > 1 && (
            <OptionalField label={t("lg.language")} set={locale !== ""}>
              <Field>
                <FieldLabel>{t("lg.language")}</FieldLabel>
                <Choice
                  label={t("lg.language")}
                  value={locale || (content?.default_locale ?? "")}
                  options={locales.map((l) => ({ value: l, label: l }))}
                  onChange={setLocale}
                />
              </Field>
            </OptionalField>
          )}
          <OptionalField label={t("lgd.effective")} set={dates.effective_at !== ""}>
            <DateField
              label={t("lgd.effective")}
              value={dates.effective_at}
              onChange={(effective_at) => setDates((d) => ({ ...d, effective_at }))}
            />
          </OptionalField>
          <OptionalField label={t("lgd.expires")} set={dates.expires_at !== ""}>
            <div className="grid grid-cols-2 gap-4">
              <DateField
                label={t("lgd.expires")}
                value={dates.expires_at}
                onChange={(expires_at) => setDates((d) => ({ ...d, expires_at }))}
              />
              <Field>
                <FieldLabel>{t("lgd.renewal")}</FieldLabel>
                <Input
                  type="number"
                  min={1}
                  max={365}
                  value={dates.renewal_days}
                  placeholder="30"
                  onChange={(e) => setDates((d) => ({ ...d, renewal_days: e.target.value }))}
                />
              </Field>
            </div>
          </OptionalField>
        </OptionalFields>
        <ErrorFix error={create.error} />
      </SheetBody>
      <SheetFooter>
        <Button
          type="button"
          variant="outline"
          disabled={!ready || create.isPending}
          onClick={(e) => submit(e, false)}
        >
          {t("lgd.save_draft")}
        </Button>
        <Button type="submit" loading={create.isPending} disabled={!ready || missing.length > 0}>
          {t("lgd.create")}
        </Button>
      </SheetFooter>
    </form>
  );
}

export function DateField({
  label,
  value,
  onChange,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
}) {
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input type="date" value={value} onChange={(e) => onChange(e.target.value)} />
    </Field>
  );
}

function FromPdf({ onCreated }: { onCreated: (doc: LegalDocument) => void }) {
  const { pid } = useLegal();
  const input = useRef<HTMLInputElement>(null);
  const [file, setFile] = useState<File | null>(null);
  const [over, setOver] = useState(false);
  const [title, setTitle] = useState("");
  const [type, setType] = useState("custom");
  const [party, setParty] = useState<string | null>(null);
  const create = useOpMutation<{ document: LegalDocument }>("legal_documents.create_from_pdf", {
    onSuccess: (r) => onCreated(r.document),
  });
  const problem =
    file?.type && file.type !== "application/pdf" ? t("lgd.not_pdf", { name: file.name }) : null;
  const take = (f: File | undefined) => {
    if (!f) return;
    setFile(f);
    if (!title) setTitle(f.name.replace(/\.pdf$/i, "").replace(/[-_]+/g, " "));
  };
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (!file || problem || !party) return;
    create.mutate({
      project_id: pid,
      party_id: party,
      title: title.trim(),
      type,
      pdf: await toBase64(file),
    });
  };
  return (
    <form onSubmit={(e) => void submit(e)} className="flex min-h-0 flex-1 flex-col">
      <SheetBody className="flex flex-col gap-5">
        <div className="flex flex-col gap-2">
          <button
            type="button"
            onClick={() => input.current?.click()}
            onDragOver={(e) => {
              e.preventDefault();
              setOver(true);
            }}
            onDragLeave={() => setOver(false)}
            onDrop={(e) => {
              e.preventDefault();
              setOver(false);
              take(e.dataTransfer.files[0]);
            }}
            className={cn(
              "flex h-32 flex-col items-center justify-center gap-2 rounded-xl border border-dashed text-body outline-none transition-[background-color,border-color,scale] spring-snappy hover:bg-muted/60 focus-visible:ring-2 focus-visible:ring-ring active:scale-[0.99]",
              over && "scale-[1.01] border-brand bg-brand-subtle",
            )}
          >
            <FileUp aria-hidden className="size-5 text-muted-foreground" />
            {file ? (
              <span className="max-w-full truncate px-4 font-medium">
                {file.name}{" "}
                <span className="font-normal text-muted-foreground">{formatBytes(file.size)}</span>
              </span>
            ) : (
              <span>{t("lgd.choose_pdf")}</span>
            )}
          </button>
          <input
            ref={input}
            type="file"
            accept="application/pdf,.pdf"
            aria-label={t("lgd.choose_pdf")}
            className="sr-only"
            tabIndex={-1}
            onChange={(e) => {
              take(e.target.files?.[0]);
              e.target.value = "";
            }}
          />
          {problem && (
            <p role="alert" className="text-destructive-foreground text-meta">
              {problem}
            </p>
          )}
        </div>
        <Field>
          <FieldLabel>{t("lgd.title")}</FieldLabel>
          <Input
            required
            maxLength={300}
            value={title}
            onChange={(e) => setTitle(e.target.value)}
          />
        </Field>
        <PartyField value={party} onChange={setParty} />
        <Field>
          <FieldLabel>{t("lgd.type")}</FieldLabel>
          <Choice
            label={t("lgd.type")}
            value={type}
            options={lgOptions("type", DOC_TYPES)}
            onChange={setType}
          />
        </Field>
        <ErrorFix error={create.error} />
      </SheetBody>
      <SheetFooter>
        <Button
          type="submit"
          loading={create.isPending}
          disabled={!file || !!problem || !party || !title.trim()}
        >
          {t("lgd.create")}
        </Button>
      </SheetFooter>
    </form>
  );
}
