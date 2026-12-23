// The "Texts" tab of the builder (14 §15, §18): the languages with what is not translated, the texts of the page over
// their defaults, and every email with its Liquid source and the rendered result.
import { Plus } from "lucide-react";
import { type RefObject, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import {
  dsrOptions,
  EMAIL_KINDS,
  EMAIL_VARS,
  languageName,
  type PartProps,
  type Preview,
} from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { Block } from "./kit";

const PAGE_TEXTS = [
  "title",
  "intro_md",
  "request_type",
  "jurisdiction",
  "submit",
  "legal_md",
  "check_email",
  "success_md",
  "closed_md",
] as const;

export function TextsPanel({
  form,
  set,
  locale,
  onLocale,
  preview,
}: PartProps & { onLocale: (locale: string) => void; preview: Preview | undefined }) {
  const strings = form.content[locale]?.strings ?? {};
  const defaults = (preview?.definition?.strings ?? {}) as Record<string, string>;
  const [find, setFind] = useState("");
  const setString = (key: string, text: string) => {
    const { [key]: _, ...rest } = strings;
    set("content", {
      ...form.content,
      [locale]: { ...form.content[locale], strings: text === "" ? rest : { ...rest, [key]: text } },
    });
  };
  const input = (key: string, label: string, mono?: boolean) => {
    const long = key.endsWith("_md") || (defaults[key]?.length ?? 0) > 60;
    const props = {
      value: strings[key] ?? "",
      // without an own text the page shows this one
      placeholder: strings[key] === undefined ? defaults[key] : undefined,
      maxLength: 50_000,
      lang: locale,
      onChange: (e: { target: { value: string } }) => setString(key, e.target.value),
    };
    return (
      <Field key={key}>
        <FieldLabel className={cn(mono && "font-mono font-normal text-mono text-muted-foreground")}>
          {label}
        </FieldLabel>
        {long ? <Textarea rows={key.endsWith("_md") ? 3 : 2} {...props} /> : <Input {...props} />}
      </Field>
    );
  };
  const q = find.trim().toLowerCase();
  const others = Object.keys(defaults)
    .filter((k) => !(PAGE_TEXTS as readonly string[]).includes(k))
    .filter((k) => !q || k.includes(q) || (defaults[k] ?? "").toLowerCase().includes(q))
    .sort();
  return (
    <>
      <Languages form={form} set={set} locale={locale} onLocale={onLocale} preview={preview} />
      <Block title={t("dsrf.page_texts")}>
        {PAGE_TEXTS.map((k) => input(k, t(`dsrf.x_${k}` as MessageKey)))}
        <Disclosure title={t("dsrf.more_texts")} panelClassName="flex flex-col gap-4 pt-3">
          <Input
            type="search"
            aria-label={t("dsrf.find_text")}
            placeholder={t("dsrf.find_text")}
            value={find}
            onChange={(e) => setFind(e.target.value)}
          />
          {others.map((k) => input(k, k, true))}
        </Disclosure>
      </Block>
      <Emails form={form} set={set} locale={locale} preview={preview} />
    </>
  );
}

export function Languages({
  form,
  set,
  locale,
  onLocale,
  preview,
}: PartProps & { onLocale: (locale: string) => void; preview: Preview | undefined }) {
  const [code, setCode] = useState("");
  const missing = locale === "en" ? 0 : (preview?.missing?.length ?? 0);
  const ok = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/.test(code) && !form.locales.includes(code);
  const add = () => {
    if (!ok) return;
    set("locales", [...form.locales, code]);
    onLocale(code);
    setCode("");
  };
  return (
    <Block title={t("dsrf.languages")} flush>
      <ul>
        {form.locales.map((l, i) => {
          const name = languageName(l);
          const actions = [
            i > 0 && {
              id: "default",
              label: t("dsrf.make_default"),
              onSelect: () => set("locales", [l, ...form.locales.filter((x) => x !== l)]),
            },
            form.locales.length > 1 && {
              id: "remove",
              label: t("dsrf.remove_language", { name }),
              destructive: true as const,
              confirm: {
                title: t("dsrf.remove_language_title", { name }),
                description: t("dsrf.remove_language_body"),
              },
              onSelect: () => {
                const { [l]: _, ...content } = form.content;
                set("content", content);
                const left = form.locales.filter((x) => x !== l);
                set("locales", left);
                if (locale === l) onLocale(left[0]);
              },
            },
          ];
          return (
            <ContextMenu
              key={l}
              actions={actions}
              render={<li />}
              className={cn(
                "flex min-h-9 items-center gap-2 rounded-lg px-2 hover:bg-muted/60",
                l === locale && "bg-muted",
              )}
            >
              <button
                type="button"
                aria-pressed={l === locale}
                onClick={() => onLocale(l)}
                className="flex min-h-9 min-w-0 flex-1 items-center gap-2 rounded-md text-start text-body outline-none focus-visible:ring-2 focus-visible:ring-ring"
              >
                <span className="truncate">{name}</span>
                <span className="font-mono text-meta text-muted-foreground">{l}</span>
                {i === 0 && <Badge variant="outline">{t("dsrf.default_language")}</Badge>}
              </button>
              {l === locale && missing > 0 && (
                <span className="text-meta text-muted-foreground tabular-nums">
                  {missing === 1
                    ? t("dsrf.untranslated_one")
                    : t("dsrf.untranslated", { n: missing })}
                </span>
              )}
              <ActionMenu size="icon-sm" actions={actions} />
            </ContextMenu>
          );
        })}
      </ul>
      <div className="flex items-center gap-2 px-2 pt-1 pb-1.5">
        <Input
          size="sm"
          className="w-28 font-mono"
          aria-label={t("dsrf.language_code")}
          placeholder="pt-BR"
          maxLength={35}
          value={code}
          aria-invalid={(code !== "" && !ok) || undefined}
          title={t("dsrf.language_bad")}
          onChange={(e) => setCode(e.target.value.trim())}
          onKeyDown={(e) => {
            if (e.key !== "Enter") return;
            e.preventDefault();
            add();
          }}
        />
        <Button type="button" variant="outline" size="sm" disabled={!ok} onClick={add}>
          <Plus aria-hidden />
          {ok ? languageName(code) : t("dsrf.add_language")}
        </Button>
      </div>
    </Block>
  );
}

function Emails({ form, set, locale, preview }: PartProps & { preview: Preview | undefined }) {
  const [kind, setKind] = useState<string>("verify");
  const subject = useRef<HTMLInputElement>(null);
  const body = useRef<HTMLTextAreaElement>(null);
  const [last, setLast] = useState<"subject" | "body">("body");
  const own = form.content[locale]?.emails?.[kind] ?? {};
  const shown = preview?.emails?.find((m) => m.kind === kind);
  const value = {
    subject: own.subject ?? shown?.template?.subject ?? "",
    body: own.body ?? shown?.template?.body ?? "",
  };
  const save = (next: { subject?: string; body?: string } | null) => {
    const { [kind]: _, ...rest } = form.content[locale]?.emails ?? {};
    const kept = Object.fromEntries(Object.entries(next ?? {}).filter(([, v]) => v !== undefined));
    set("content", {
      ...form.content,
      [locale]: {
        ...form.content[locale],
        emails: Object.keys(kept).length
          ? { ...rest, [kind]: kept as Record<string, string> }
          : rest,
      },
    });
  };
  const insert = (name: string) => {
    const el = (last === "subject" ? (subject as RefObject<HTMLElement | null>) : body)
      .current as HTMLInputElement | null;
    const at = el?.selectionStart ?? value[last].length;
    const to = el?.selectionEnd ?? at;
    const text = `{{ ${name} }}`;
    save({ ...own, [last]: value[last].slice(0, at) + text + value[last].slice(to) });
    requestAnimationFrame(() => {
      el?.focus();
      el?.setSelectionRange(at + text.length, at + text.length);
    });
  };
  const custom = own.subject !== undefined || own.body !== undefined;
  return (
    <Block
      title={t("dsrf.emails")}
      actions={
        <Choice
          size="sm"
          label={t("dsrf.email")}
          value={kind}
          options={dsrOptions("m", EMAIL_KINDS)}
          onChange={setKind}
        />
      }
    >
      <Field>
        <FieldLabel>{t("dsrf.subject")}</FieldLabel>
        <Input
          ref={subject}
          value={value.subject}
          maxLength={500}
          lang={locale}
          onFocus={() => setLast("subject")}
          onChange={(e) => save({ ...own, subject: e.target.value })}
        />
      </Field>
      <Field>
        <FieldLabel>{t("dsrf.body")}</FieldLabel>
        <Textarea
          ref={body}
          rows={8}
          className="font-mono text-mono"
          value={value.body}
          maxLength={50_000}
          lang={locale}
          onFocus={() => setLast("body")}
          onChange={(e) => save({ ...own, body: e.target.value })}
        />
      </Field>
      <div className="flex min-h-7 flex-wrap items-center gap-1.5">
        <span className="text-meta text-muted-foreground">{t("dsrf.variables")}</span>
        {(EMAIL_VARS[kind] ?? []).map((v) => (
          <Button
            key={v}
            type="button"
            size="xs"
            variant="outline"
            className="font-mono"
            // the caret stays where the variable goes
            onMouseDown={(e) => e.preventDefault()}
            onClick={() => insert(v)}
          >
            {v}
          </Button>
        ))}
        <Button
          type="button"
          size="xs"
          variant="ghost"
          className={cn("ms-auto", !custom && "invisible")}
          onClick={() => save(null)}
        >
          {t("dsrf.reset_text")}
        </Button>
      </div>
      <figure className="flex min-w-0 flex-col gap-1.5 rounded-lg bg-muted/60 p-3">
        <figcaption className="font-medium text-body">{shown?.subject}</figcaption>
        <p className="whitespace-pre-wrap break-words text-body text-muted-foreground">
          {shown?.text}
        </p>
      </figure>
    </Block>
  );
}
