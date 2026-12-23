// The editor of a legal template (22 §12, §27): the text with completion and the server's problems underlined where they
// are, a menu that puts variables and signature fields at the caret, the form of the variables, and beside them the
// filled document as a page or the real PDF, for any counterparty and language.
import { keepPreviousData } from "@tanstack/react-query";
import { Braces, CircleAlert, FileX2, Languages, PenLine, Plus, Trash2 } from "lucide-react";
import { useMemo, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { CodeEditor } from "@/components/editor";
import { DocumentFrame, PartyPicker, PdfFrame, useLegal } from "@/components/legal/parts";
import { type Vars, VarsForm } from "@/components/legal/vars-form";
import { QueryError } from "@/components/states";
import { ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Menu,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuTrigger,
} from "@/components/ui/menu";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { Segmented } from "@/components/widgets/look-editor";
import { ApiError, useOpQuery } from "@/lib/api";
import { languageName } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import {
  type LegalTemplate,
  type LintError,
  lg,
  lgOptions,
  lintErrors,
  lintMarkers,
  lintPlace,
  PAGE_BREAK,
  renameVar,
  SIGN_TAGS,
  type TemplateContent,
  type TemplatePreview,
  templateCompletions,
  VAR_KINDS,
  type VarKind,
  type VarSchema,
  varKind,
  varSchema,
  varUses,
} from "@/lib/legal";
import { useDebounced } from "@/lib/use-debounced";
import { cn, popIn } from "@/lib/utils";

const NAME = /^[a-z][a-z0-9_]{0,63}$/;
const LOCALE = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/;

/** The filled draft, asked for once typing stops; its refusal carries the problems of the text. */
export function useTemplatePreview(
  template: Pick<LegalTemplate, "id">,
  content: TemplateContent,
  opts: { locale: string; party: string | null; vars: Vars; pdf: boolean },
) {
  const { pid, env, canWrite } = useLegal();
  const settled = useDebounced(content, 350);
  const vars = useDebounced(opts.vars, 350);
  const q = useOpQuery<TemplatePreview>(
    "legal_templates.preview",
    {
      project_id: pid,
      env_id: env.id,
      id: template.id,
      content: settled,
      // a language that was just removed is not asked for
      locale: settled.locales[opts.locale] ? opts.locale : settled.default_locale,
      party_id: opts.party ?? undefined,
      vars,
      pdf: opts.pdf,
    },
    { enabled: canWrite, placeholderData: keepPreviousData, retry: false },
  );
  // an error drops the placeholder: the last page that worked stays beside the problems
  const [last, setLast] = useState<TemplatePreview>();
  if (q.data && q.data !== last) setLast(q.data);
  const errors = useMemo(() => (q.isError ? lintErrors(q.error) : []), [q.isError, q.error]);
  return { data: q.data ?? last, error: q.isError ? q.error : null, errors, retry: q.refetch };
}

export function TemplateEditor({
  template,
  content,
  onChange,
  readOnly,
  saveErrors,
}: {
  template: LegalTemplate;
  content: TemplateContent;
  onChange: (c: TemplateContent) => void;
  readOnly: boolean;
  /** what the last save refused, until the text changes */
  saveErrors: LintError[];
}) {
  const [part, setPart] = useState<"text" | "variables">("text");
  const [picked, setLocale] = useState(content.default_locale);
  const locale = content.locales[picked] ? picked : content.default_locale;
  const [party, setParty] = useState<string | null>(null);
  const [vars, setVars] = useState<Vars>({});
  const [mode, setMode] = useState<"page" | "pdf">("page");
  const [side, setSide] = useState<"edit" | "preview">("edit");
  const insert = useRef<((text: string) => void) | null>(null);
  const preview = useTemplatePreview(template, content, {
    locale,
    party,
    vars,
    pdf: mode === "pdf",
  });
  const errors = saveErrors.length ? saveErrors : preview.errors;
  const text = content.locales[locale] ?? { title: "", body: "" };
  const setText = (p: Partial<typeof text>) =>
    onChange({ ...content, locales: { ...content.locales, [locale]: { ...text, ...p } } });
  const names = Object.keys(content.vars_schema.properties ?? {});
  const completions = useMemo(
    () => templateCompletions(content, template.audience),
    [content, template.audience],
  );
  const markers = useMemo(
    () => lintMarkers(errors, locale, text.body),
    [errors, locale, text.body],
  );
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="lg:hidden">
        <Segmented
          label={t("lgt.side")}
          value={side}
          options={[
            ["edit", t("lgt.edit")],
            ["preview", t("lgt.preview")],
          ]}
          onChange={setSide}
        />
      </div>
      <div className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-2 lg:items-start">
        <section
          aria-label={t("lgt.text")}
          className={cn("flex min-w-0 flex-col gap-3", side === "preview" && "max-lg:hidden")}
        >
          <div className="flex min-h-8 flex-wrap items-center gap-2">
            <Segmented
              label={t("lgt.part")}
              value={part}
              options={[
                ["text", t("lgt.text")],
                ["variables", t("lgt.variables_n", { n: names.length })],
              ]}
              onChange={setPart}
            />
            <div className="ms-auto flex items-center gap-1">
              <LanguageMenu
                content={content}
                locale={locale}
                readOnly={readOnly}
                onLocale={setLocale}
                onChange={onChange}
              />
              {!readOnly && part === "text" && (
                <InsertMenu
                  names={names}
                  signed={template.audience === "customer"}
                  onInsert={(s) => insert.current?.(s)}
                  onVariables={() => setPart("variables")}
                />
              )}
            </div>
          </div>
          {/* both stay mounted: the editor keeps its undo steps and scroll */}
          <div className={cn("flex min-w-0 flex-col gap-3", part !== "text" && "hidden")}>
            <Input
              aria-label={t("lgt.doc_title")}
              placeholder={t("lgt.doc_title")}
              value={text.title}
              maxLength={300}
              readOnly={readOnly}
              lang={locale}
              onChange={(e) => setText({ title: e.target.value })}
            />
            <CodeEditor
              language="liquid"
              label={t("lgt.body")}
              value={text.body}
              onChange={(body) => body !== text.body && setText({ body })}
              readOnly={readOnly}
              height={520}
              completions={completions}
              markers={markers}
              insertRef={insert}
            />
            <Problems
              errors={errors}
              locale={locale}
              body={text.body}
              many={Object.keys(content.locales).length > 1}
              onLocale={setLocale}
            />
          </div>
          {part === "variables" && (
            <VariablesPanel content={content} onChange={onChange} readOnly={readOnly} />
          )}
          <p className="text-meta text-muted-foreground">{t("lgt.not_advice")}</p>
        </section>
        <section
          aria-label={t("lgt.preview")}
          className={cn(
            "flex min-w-0 flex-col gap-3 lg:sticky lg:top-6",
            side === "edit" && "max-lg:hidden",
          )}
        >
          <div className="flex min-h-8 flex-wrap items-center gap-2">
            <Segmented
              label={t("lgd.view")}
              value={mode}
              options={[
                ["page", t("lgd.view_page")],
                ["pdf", t("lgd.view_pdf")],
              ]}
              onChange={setMode}
            />
            {template.audience === "customer" && (
              <div className="w-52 min-w-0">
                <PartyPicker value={party} onChange={setParty} none={t("lgt.no_party")} />
              </div>
            )}
            {names.length > 0 && (
              <Popover>
                <PopoverTrigger render={<Button variant="outline" />}>
                  <Braces aria-hidden />
                  {t("lgt.values")}
                </PopoverTrigger>
                <PopoverPopup align="end" className="max-h-[70dvh] w-96 overflow-y-auto">
                  <VarsForm content={content} vars={vars} onChange={setVars} />
                </PopoverPopup>
              </Popover>
            )}
          </div>
          <PreviewPane preview={preview} mode={mode} />
        </section>
      </div>
    </div>
  );
}

function PreviewPane({
  preview: p,
  mode,
}: {
  preview: ReturnType<typeof useTemplatePreview>;
  mode: "page" | "pdf";
}) {
  const { canWrite } = useLegal();
  const missing = p.data?.missing ?? [];
  if (!canWrite)
    return (
      <p className="py-12 text-center text-body text-muted-foreground">{t("lgt.no_preview")}</p>
    );
  // a refusal without a list of problems is no lint: it says itself what to do
  const other = p.error && p.errors.length === 0 ? p.error : null;
  if (other && !p.data)
    return <QueryError error={other} retry={() => void p.retry()} className="" />;
  const frame = "h-[calc(100dvh-22.75rem)] min-h-96";
  return (
    <div className="flex min-w-0 flex-col gap-3">
      {mode === "pdf" ? (
        <PdfFrame data={p.data?.pdf} title={t("lgt.preview")} className={frame} />
      ) : (
        <DocumentFrame
          html={p.data?.html ?? ""}
          title={t("lgt.preview")}
          lang={p.data?.locale}
          className={frame}
        />
      )}
      {/* always there: the document neither moves nor is covered when something is to be said */}
      <div role="status" className="h-12 overflow-y-auto text-body">
        {(other || missing.length > 0 || p.errors.length > 0) && (
          <p className={cn(popIn, "min-w-0 break-words")}>
            {other
              ? other instanceof ApiError
                ? other.message
                : t("dsrf.preview_failed")
              : p.errors.length > 0
                ? t(p.data ? "lgt.preview_old" : "lgt.preview_none")
                : t("lgt.missing", { names: missing.join(", ") })}
          </p>
        )}
      </div>
    </div>
  );
}

/** The problems under the editor, each with its line; its height is kept so the page never moves while typing. */
export function Problems({
  errors,
  locale,
  body,
  many,
  onLocale,
}: {
  errors: LintError[];
  locale: string;
  body: string;
  many: boolean;
  onLocale: (l: string) => void;
}) {
  return (
    <ul
      aria-label={t("lgt.problems")}
      aria-live="polite"
      className="flex h-18 flex-col gap-1 overflow-y-auto text-body"
    >
      {errors.map((e) => {
        const here = !e.locale || e.locale === locale;
        const line = here && e.locale ? lintPlace(e.message, body).line : null;
        return (
          <li key={`${e.locale}-${e.message}`} className={cn("flex items-start gap-2", popIn)}>
            <CircleAlert
              aria-hidden
              className="mt-0.5 size-4 shrink-0 text-destructive-foreground"
            />
            <span className="min-w-0 break-words">
              {e.message}
              {line !== null && !/\bline \d/i.test(e.message) && (
                <span className="text-muted-foreground"> {t("lgt.at_line", { n: line })}</span>
              )}
            </span>
            {many && !here && e.locale && (
              <Button size="xs" variant="outline" onClick={() => onLocale(e.locale ?? locale)}>
                {languageName(e.locale)}
              </Button>
            )}
          </li>
        );
      })}
    </ul>
  );
}

function InsertMenu({
  names,
  signed,
  onInsert,
  onVariables,
}: {
  names: string[];
  signed: boolean;
  onInsert: (text: string) => void;
  onVariables: () => void;
}) {
  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" />}>
        <Plus aria-hidden />
        {t("lgt.insert")}
      </MenuTrigger>
      <MenuPopup align="end" className="max-h-[70dvh] w-64">
        <MenuGroup>
          <MenuGroupLabel>{t("lgd.variables")}</MenuGroupLabel>
          {names.map((n) => (
            <MenuItem key={n} onClick={() => onInsert(`{{ vars.${n} }}`)}>
              <Braces aria-hidden />
              <span className="truncate font-mono text-mono">{n}</span>
            </MenuItem>
          ))}
          <MenuItem onClick={onVariables}>
            <Plus aria-hidden />
            {t("lgt.new_var")}
          </MenuItem>
        </MenuGroup>
        {signed && (
          <>
            <MenuSeparator />
            <MenuGroup>
              <MenuGroupLabel>{t("lgt.sign_fields")}</MenuGroupLabel>
              {SIGN_TAGS.filter((s) => s.role !== "witness" && s.kind !== "initials").map((s) => (
                <MenuItem key={s.tag} onClick={() => onInsert(s.text)}>
                  <PenLine aria-hidden />
                  {s.label()}
                </MenuItem>
              ))}
            </MenuGroup>
          </>
        )}
        <MenuSeparator />
        <MenuItem onClick={() => onInsert(`\n${PAGE_BREAK}\n`)}>
          <FileX2 aria-hidden />
          {t("lgt.page_break")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}

function LanguageMenu({
  content,
  locale,
  readOnly,
  onLocale,
  onChange,
}: {
  content: TemplateContent;
  locale: string;
  readOnly: boolean;
  onLocale: (l: string) => void;
  onChange: (c: TemplateContent) => void;
}) {
  const locales = Object.keys(content.locales);
  const [adding, setAdding] = useState(false);
  const [code, setCode] = useState("");
  const ok = LOCALE.test(code) && !content.locales[code];
  const add = () => {
    if (!ok) return;
    const from = content.locales[locale];
    onChange({ ...content, locales: { ...content.locales, [code]: { ...from } } });
    onLocale(code);
    setAdding(false);
  };
  const { [locale]: gone, ...others } = content.locales;
  return (
    <>
      {locales.length > 1 && (
        <Choice
          label={t("lg.language")}
          value={locale}
          options={locales.map((l) => ({ value: l, label: languageName(l) }))}
          onChange={onLocale}
        />
      )}
      {!readOnly && (
        <ActionMenu
          label={t("lgt.languages")}
          actions={[
            {
              id: "add",
              label: t("lgt.add_language"),
              icon: <Languages aria-hidden />,
              onSelect: () => {
                setCode("");
                setAdding(true);
              },
            },
            locale !== content.default_locale && {
              id: "default",
              label: t("lgt.make_default", { name: languageName(locale) }),
              onSelect: () => onChange({ ...content, default_locale: locale }),
            },
            locale !== content.default_locale &&
              !!gone && {
                id: "remove",
                label: t("lgt.remove_language", { name: languageName(locale) }),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("lgt.remove_language_title", { name: languageName(locale) }),
                  description: t("lgt.remove_language_body"),
                },
                onSelect: () => {
                  onChange({ ...content, locales: others });
                  onLocale(content.default_locale);
                },
              },
          ]}
        />
      )}
      <Dialog open={adding} onOpenChange={setAdding}>
        <DialogPopup size="sm">
          <DialogHeader>
            <DialogTitle>{t("lgt.add_language")}</DialogTitle>
          </DialogHeader>
          <form
            onSubmit={(e) => {
              e.preventDefault();
              add();
            }}
          >
            <DialogPanel>
              <Field>
                <FieldLabel>{t("lgt.language_code")}</FieldLabel>
                <Input
                  autoFocus
                  className="font-mono"
                  value={code}
                  placeholder="de"
                  maxLength={20}
                  onChange={(e) => setCode(e.target.value.trim())}
                />
                <FieldDescription className="min-h-4">
                  {content.locales[code]
                    ? t("lgt.language_there")
                    : LOCALE.test(code)
                      ? languageName(code)
                      : null}
                </FieldDescription>
              </Field>
            </DialogPanel>
            <DialogFooter>
              <Button type="submit" disabled={!ok}>
                {t("lgt.add_language")}
              </Button>
            </DialogFooter>
          </form>
        </DialogPopup>
      </Dialog>
    </>
  );
}

const FILLED_BY = ["owner", "party", "public"] as const;

/** The variables of the template: what they are called, what they take, who fills them. */
export function VariablesPanel({
  content,
  onChange,
  readOnly,
}: {
  content: TemplateContent;
  onChange: (c: TemplateContent) => void;
  readOnly: boolean;
}) {
  const props = content.vars_schema.properties ?? {};
  const entries = Object.entries(props);
  const [added, setAdded] = useState<string | null>(null);
  // a rename keeps the open row and its focus, a deleted one takes what was typed in it along
  const ids = useRef(new Map<string, number>());
  const made = useRef(0);
  const idOf = (name: string) => {
    const id = ids.current.get(name) ?? made.current++;
    ids.current.set(name, id);
    return id;
  };
  const rename = (name: string, to: string) => {
    ids.current.set(to, idOf(name));
    ids.current.delete(name);
    onChange(renameVar(content, name, to));
  };
  const patch = (properties: Record<string, VarSchema>, rest: Partial<TemplateContent> = {}) =>
    onChange({
      ...content,
      ...rest,
      vars_schema: { ...content.vars_schema, ...rest.vars_schema, properties },
    });
  const add = () => {
    let name = "new_variable";
    for (let i = 2; props[name]; i++) name = `new_variable_${i}`;
    setAdded(name);
    patch({ ...props, [name]: varSchema("text") });
  };
  const remove = (name: string) => {
    ids.current.delete(name);
    const { [name]: _, ...rest } = props;
    const { [name]: __, ...filled } = content.filled_by;
    patch(rest, {
      filled_by: filled,
      vars_schema: {
        ...content.vars_schema,
        ...(content.vars_schema.required && {
          required: content.vars_schema.required.filter((k) => k !== name),
        }),
      },
    });
  };
  return (
    <div className="flex min-w-0 flex-col gap-3">
      {entries.length === 0 ? (
        <p className="rounded-xl border border-dashed py-8 text-center text-body text-muted-foreground">
          {t("lgt.no_vars")}
        </p>
      ) : (
        <ul className="flex min-w-0 flex-col rounded-xl border bg-card p-1.5">
          {entries.map(([name, schema]) => {
            const uses = varUses(content, name);
            const required = content.vars_schema.required?.includes(name) ?? false;
            const by = content.filled_by[name] ?? "owner";
            const actions = readOnly
              ? []
              : ([
                  {
                    id: "delete",
                    label: t("lgt.delete_var"),
                    name: t("lgt.delete_var_name", { name }),
                    icon: <Trash2 aria-hidden />,
                    destructive: true as const,
                    confirm: {
                      title: t("lgt.delete_var_title", { name }),
                      description:
                        uses > 0 ? t("lgt.delete_var_used", { n: uses }) : t("lgt.delete_var_free"),
                    },
                    onSelect: () => remove(name),
                  },
                ] as const);
            return (
              <ContextMenu
                key={idOf(name)}
                actions={actions}
                render={<li />}
                className="flex min-w-0 items-start gap-1 rounded-lg px-2 py-0.5 hover:bg-muted/60"
              >
                <Disclosure
                  className="flex-1"
                  defaultOpen={name === added}
                  triggerClassName="min-h-9 rounded-md"
                  panelClassName="pt-2 pb-4"
                  title={
                    <span className="flex min-w-0 items-baseline gap-2">
                      <span className="truncate font-mono text-mono">{name}</span>
                      {required && <span className="text-destructive-foreground">*</span>}
                      <span className="shrink-0 text-meta text-muted-foreground">
                        {t(`lgt.kind_${varKind(schema)}`)} · {lg("by", by)}
                        {uses === 0 && ` · ${t("lgt.unused")}`}
                      </span>
                    </span>
                  }
                >
                  <VariableForm
                    name={name}
                    schema={schema}
                    required={required}
                    by={by}
                    taken={props}
                    readOnly={readOnly}
                    onRename={(to) => rename(name, to)}
                    onSchema={(s) => patch({ ...props, [name]: s })}
                    onRequired={(on) =>
                      patch(props, {
                        vars_schema: {
                          ...content.vars_schema,
                          required: on
                            ? [...(content.vars_schema.required ?? []), name]
                            : (content.vars_schema.required ?? []).filter((k) => k !== name),
                        },
                      })
                    }
                    onBy={(v) =>
                      onChange({
                        ...content,
                        filled_by: {
                          ...content.filled_by,
                          [name]: v as TemplateContent["filled_by"][string],
                        },
                      })
                    }
                  />
                </Disclosure>
                <ActionMenu
                  size="icon-sm"
                  className="mt-0.5"
                  label={t("lgt.var_actions", { name })}
                  actions={actions}
                />
              </ContextMenu>
            );
          })}
        </ul>
      )}
      {!readOnly && (
        <Button variant="outline" className="self-start" onClick={add}>
          <Plus aria-hidden />
          {t("lgt.add_var")}
        </Button>
      )}
    </div>
  );
}

function VariableForm({
  name,
  schema: s,
  required,
  by,
  taken,
  readOnly,
  onRename,
  onSchema,
  onRequired,
  onBy,
}: {
  name: string;
  schema: VarSchema;
  required: boolean;
  by: string;
  taken: Record<string, unknown>;
  readOnly: boolean;
  onRename: (to: string) => void;
  onSchema: (s: VarSchema) => void;
  onRequired: (on: boolean) => void;
  onBy: (v: string) => void;
}) {
  const [typed, setTyped] = useState(name);
  const kind = varKind(s);
  const ok = typed === name || (NAME.test(typed) && !(typed in taken));
  const text = (label: string, value: string, set: (v: string) => void) => (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Input value={value} maxLength={2000} onChange={(e) => set(e.target.value)} />
    </Field>
  );
  const { default: _, ...plain } = s;
  return (
    <fieldset disabled={readOnly} className="@container min-w-0">
      <div className="grid gap-x-5 gap-y-4 @md:grid-cols-2">
        <Field>
          <FieldLabel>{t("lgp.name")}</FieldLabel>
          <Input
            className="font-mono"
            value={typed}
            maxLength={64}
            aria-invalid={!ok || undefined}
            title={ok ? undefined : t("lgt.var_bad")}
            onChange={(e) => setTyped(e.target.value)}
            // renamed in every text when it is done, not at every letter
            onBlur={() => (ok ? typed !== name && onRename(typed) : setTyped(name))}
          />
        </Field>
        <Field>
          <FieldLabel>{t("lgt.kind")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("lgt.kind")}
            value={kind}
            options={[...VAR_KINDS, ...(kind === "json" ? (["json"] as const) : [])].map((k) => ({
              value: k,
              label: t(`lgt.kind_${k}`),
            }))}
            onChange={(k) => onSchema(varSchema(k as VarKind, s))}
          />
        </Field>
        <Field>
          <FieldLabel>{t("lgt.filled_by")}</FieldLabel>
          <Choice
            className="w-full"
            label={t("lgt.filled_by")}
            value={by}
            options={lgOptions("by", FILLED_BY)}
            onChange={onBy}
          />
        </Field>
        {kind !== "bool" && kind !== "list" && kind !== "json" && (
          <Field>
            <FieldLabel>{t("lgt.default")}</FieldLabel>
            <Input
              type={kind === "number" ? "number" : "text"}
              value={s.default == null ? "" : String(s.default)}
              onChange={(e) =>
                onSchema(
                  e.target.value === ""
                    ? plain
                    : {
                        ...s,
                        default: kind === "number" ? Number(e.target.value) : e.target.value,
                      },
                )
              }
            />
          </Field>
        )}
        <div className="@md:col-span-2">
          {text(t("lgt.question"), s.description ?? "", (description) =>
            onSchema({ ...s, description: description || undefined }),
          )}
        </div>
        {kind === "choice" && (
          <Field className="@md:col-span-2">
            <FieldLabel>{t("lgt.choices")}</FieldLabel>
            <Textarea
              rows={3}
              value={(s.enum ?? []).join("\n")}
              onChange={(e) => onSchema({ ...s, enum: e.target.value.split("\n") })}
              onBlur={() => {
                const list = [...new Set((s.enum ?? []).map((v) => v.trim()).filter(Boolean))];
                onSchema({ ...s, enum: list.length ? list : [t("lgt.first_choice")] });
              }}
            />
          </Field>
        )}
        {kind !== "bool" && (
          <div className="flex items-center justify-between gap-3 @md:col-span-2">
            <span className="font-medium text-body">{t("lgt.required")}</span>
            <Switch
              aria-label={t("lgt.required")}
              checked={required}
              onCheckedChange={onRequired}
            />
          </div>
        )}
      </div>
    </fieldset>
  );
}
