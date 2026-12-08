// The message template editor (08 `/messaging/templates/$templateId`, 05 §11.5, R-28): Monaco with Liquid around
// MJML (or raw HTML when the server cannot compile MJML) or a React email (TSX, 19 §10) per locale, one-line subject
// and preheader, completion from the variable namespace, markers from `templates.validate` (also the Compile button
// and the HTML output tab of a React body), and a live preview (`templates.render_preview` of the unsaved draft) as
// desktop, mobile or plain text for a chosen user and sample data. Repo templates open read-only.
import { Link } from "@tanstack/react-router";
import { ExternalLink, Hammer, Monitor, Plus, Smartphone, TriangleAlert } from "lucide-react";
import { type ReactNode, useMemo, useState } from "react";
import { Choice } from "@/components/data/parts";
import { CodeEditor } from "@/components/editor";
import type { EditorMarker } from "@/components/editor/monaco";
import { F, useScope } from "@/components/marketing/shared";
import { Panel } from "@/components/page";
import { Badge } from "@/components/ui/badge";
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
import { Disclosure } from "@/components/ui/disclosure";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Kbd } from "@/components/ui/kbd";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { isMac } from "@/lib/actions";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import {
  bodiesOf,
  bodyFormat,
  type EmailBody,
  namespaceCompletions,
  type Preview,
  partsOf,
  previewDoc,
  renderMode,
  switchBody,
  type Template,
  type TemplateCaps,
  type TemplateContent,
  type TemplateIssue,
  type TemplateValidation,
} from "@/lib/marketing";
import { can } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

const ONE_LINE = new Set(["subject", "preheader"]);

export const partLabel = (p: string) =>
  (t(`mk.part_${p}` as MessageKey) as string | undefined) ?? p;

/** The editor language of a code part. */
const languageOf = (part: string) =>
  part === "json" ? "json" : part === "text" ? "plaintext" : part === "tsx" ? "ket-tsx" : "liquid";

/** The read-only tab of a React body: the compiled Liquid HTML. */
const OUTPUT = "output";

/** Markers for one part: a "line N[, column M]" in the message places it, else line 1. */
export function markersOf(issues: TemplateIssue[], locale: string, part: string): EditorMarker[] {
  return issues
    .filter((i) => (i.locale ?? locale) === locale && i.part === part)
    .map((i) => {
      const m = /line (\d+)(?:,? col(?:umn)? (\d+))?/i.exec(i.message);
      return { line: m ? Number(m[1]) : 1, col: m?.[2] ? Number(m[2]) : 1, message: i.message };
    });
}

export function TemplateEditor({
  template: tpl,
  caps,
  draft,
  setDraft,
  locale,
  setLocale,
}: {
  template: Template;
  caps: TemplateCaps | undefined;
  draft: TemplateContent;
  setDraft: (c: TemplateContent) => void;
  locale: string;
  setLocale: (l: string) => void;
}) {
  const { project } = useScope();
  const repo = tpl.source === "repo";
  const member = can(project, "messaging:write");
  const write = member && !repo;
  const mjml = caps?.mjml ?? true;
  const locales = Object.keys(draft.locales ?? {});
  const values = draft.locales?.[locale] ?? {};
  const email = tpl.channel === "email";
  const body = email ? bodyFormat(values, mjml) : undefined;
  const react = body === "tsx";
  const parts = partsOf(caps, tpl.channel, mjml, body);
  const oneLine = parts.filter((p) => ONE_LINE.has(p));
  // the HTML output comes from templates.validate (messaging:write), also for read-only repo templates
  const code = [...parts.filter((p) => !ONE_LINE.has(p)), ...(react && member ? [OUTPUT] : [])];
  const [picked, setPart] = useState(code[0] ?? "json");
  const part = code.includes(picked) ? picked : (code[0] ?? "json");
  const [adding, setAdding] = useState(false);
  // bodies switched away from, per locale, until the editor closes: switching back restores them; only the
  // active body is saved
  const [kept, setKept] = useState<Record<string, Record<string, string>>>({});
  const setValues = (next: Record<string, string>) =>
    setDraft({ ...draft, locales: { ...draft.locales, [locale]: next } });
  const set = (p: string, v: string) => setValues({ ...values, [p]: v });
  const completions = useMemo(() => namespaceCompletions(caps?.namespace), [caps]);

  // the editor's markers: the save-time checks on the draft, a moment after typing stops (React bodies compile on
  // the server, so they wait a little longer); Compile (⌘B) checks the draft as it is now
  const debounced = useDebounced(draft, react ? 800 : 600);
  const [now, setNow] = useState<TemplateContent | null>(null);
  const checked = now === draft ? now : debounced;
  const validation = useOpQuery<TemplateValidation>(
    "templates.validate",
    { project_id: project.id, key: tpl.key, channel: tpl.channel, content: checked },
    { enabled: member && locales.length > 0, staleTime: Number.POSITIVE_INFINITY },
  );
  const issues = validation.data?.errors ?? [];
  const other = issues.filter((i) => !i.part || !parts.includes(i.part));
  const compiled = validation.data?.compiled?.locales?.[locale];
  const compile = () => {
    setNow(draft);
    if (checked === draft) void validation.refetch();
  };

  return (
    <div className="flex min-w-0 flex-col gap-4">
      <div className="flex flex-wrap items-center gap-2">
        <Choice
          label={t("mk.locale")}
          value={locale}
          options={locales.map((l) => ({
            value: l,
            label: l === (draft.default_locale ?? locales[0]) ? t("mk.locale_default", { l }) : l,
          }))}
          onChange={setLocale}
        />
        {write && (
          <Button variant="ghost" size="sm" onClick={() => setAdding(true)}>
            <Plus aria-hidden />
            {t("mk.add_locale")}
          </Button>
        )}
        {repo && tpl.repo_paths?.locales?.[locale] && (
          <RepoFiles paths={tpl.repo_paths.locales[locale]} />
        )}
        {email && write && (
          <BodyFormat
            value={body ?? "mjml"}
            mjml={mjml}
            onChange={(to) => {
              const aside = { ...kept[locale], ...bodiesOf(values) };
              setKept({ ...kept, [locale]: aside });
              setValues(switchBody(values, to, aside));
              setPart(to);
            }}
          />
        )}
      </div>
      {oneLine.map((p) => (
        <F key={`${locale}-${p}`} label={partLabel(p)}>
          <Input
            value={values[p] ?? ""}
            readOnly={!write}
            aria-invalid={
              issues.some((i) => i.part === p && (i.locale ?? locale) === locale) || undefined
            }
            onChange={(e) => set(p, e.target.value)}
          />
          {issues
            .filter((i) => i.part === p && (i.locale ?? locale) === locale)
            .map((i) => (
              <p key={i.message} className="text-meta text-destructive-foreground">
                {i.message}
              </p>
            ))}
        </F>
      ))}
      <div
        className="flex min-w-0 flex-col gap-2"
        onKeyDownCapture={(e) => {
          if (react && write && (e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "b") {
            e.preventDefault();
            compile();
          }
        }}
      >
        {(code.length > 1 || react) && (
          <div className="flex min-w-0 flex-wrap items-center justify-between gap-2">
            {code.length > 1 ? (
              <Tabs value={part} onValueChange={(v) => setPart(String(v))}>
                <TabsList>
                  {code.map((p) => (
                    <TabsTab key={p} value={p}>
                      {partLabel(p)}
                    </TabsTab>
                  ))}
                </TabsList>
              </Tabs>
            ) : (
              <span />
            )}
            {react && (
              <div className="flex items-center gap-2">
                <Badge variant="outline">
                  {renderMode(values.tsx) === "per_message"
                    ? t("mk.render_per_message")
                    : t("mk.render_static")}
                </Badge>
                {write && (
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={compile}
                    disabled={validation.isFetching}
                  >
                    <Hammer aria-hidden />
                    {t("mk.compile")}
                    <Kbd>{isMac() ? "⌘B" : "Ctrl B"}</Kbd>
                  </Button>
                )}
              </div>
            )}
          </div>
        )}
        {part === OUTPUT ? (
          compiled?.html ? (
            <CodeEditor
              key={`${locale}-output`}
              label={`${partLabel(OUTPUT)} (${locale})`}
              language="liquid"
              value={compiled.html}
              onChange={() => {}}
              readOnly
              grow={{ min: 360, max: 720 }}
            />
          ) : (
            <p className="rounded-lg border border-dashed px-4 py-10 text-center text-body text-muted-foreground">
              {validation.isFetching
                ? t("mk.compiling")
                : write
                  ? t("mk.output_empty")
                  : t("mk.output_none")}
            </p>
          )
        ) : (
          <CodeEditor
            key={`${locale}-${part}`}
            label={`${partLabel(part)} (${locale})`}
            language={languageOf(part)}
            value={values[part] ?? ""}
            onChange={(v) => set(part, v)}
            readOnly={!write}
            completions={part === "json" || part === "tsx" ? undefined : completions}
            markers={markersOf(issues, locale, part)}
            grow={{ min: 360, max: 720 }}
          />
        )}
      </div>
      {(other.length > 0 || (validation.data?.warnings.length ?? 0) > 0) && (
        <ul className="flex flex-col gap-1 text-meta" aria-label={t("mk.checks")}>
          {other.map((i) => (
            <li key={`${i.locale}-${i.message}`} className="text-destructive-foreground">
              {i.locale ? `${i.locale}: ` : ""}
              {i.message}
            </li>
          ))}
          {validation.data?.warnings.map((w) => (
            <li key={w} className="flex items-start gap-1.5 text-warning-foreground">
              <TriangleAlert aria-hidden className="mt-0.5 size-3 shrink-0" />
              {w}
            </li>
          ))}
        </ul>
      )}
      {adding && (
        <AddLocale
          existing={locales}
          onClose={() => setAdding(false)}
          onAdd={(l) => {
            // a new locale starts as a copy of the default one, so only the words change
            const from = draft.locales?.[draft.default_locale ?? locales[0]] ?? {};
            setDraft({ ...draft, locales: { ...draft.locales, [l]: { ...from } } });
            setLocale(l);
            setAdding(false);
          }}
        />
      )}
    </div>
  );
}

/** The email body format of a locale: MJML (or HTML) or React. */
function BodyFormat({
  value,
  mjml,
  onChange,
}: {
  value: EmailBody;
  mjml: boolean;
  onChange: (to: EmailBody) => void;
}) {
  const markup: EmailBody = mjml ? "mjml" : "html";
  return (
    <Tabs
      value={value === "tsx" ? "tsx" : markup}
      onValueChange={(v) => v !== value && onChange(v as EmailBody)}
      className="ms-auto"
    >
      <TabsList variant="segmented" aria-label={t("mk.body_format")}>
        <TabsTab value={markup}>{partLabel(markup)}</TabsTab>
        <TabsTab value="tsx">{partLabel("tsx")}</TabsTab>
      </TabsList>
    </Tabs>
  );
}

function RepoFiles({ paths }: { paths: { body?: string; text?: string } }) {
  const { org, project, env } = useScope();
  return (
    <span className="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-meta text-muted-foreground">
      {[paths.body, paths.text].filter(Boolean).map((p) => (
        <span key={p} className="truncate font-mono">
          {p}
        </span>
      ))}
      {paths.body && (
        <Link
          to="/$org/$project/$env/git"
          params={{ org: org.slug, project: project.slug, env: env.slug }}
          search={{ path: paths.body, ref: `env/${env.slug}` }}
          className="inline-flex items-center gap-1 text-foreground underline-offset-2 hover:underline"
        >
          {t("mk.edit_in_repo")}
          <ExternalLink aria-hidden className="size-3" />
        </Link>
      )}
    </span>
  );
}

function AddLocale({
  existing,
  onAdd,
  onClose,
}: {
  existing: string[];
  onAdd: (l: string) => void;
  onClose: () => void;
}) {
  const [l, setL] = useState("");
  const ok = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/.test(l) && !existing.includes(l);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok) onAdd(l);
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.add_locale")}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <F label={t("mk.locale")} hint={t("mk.locale_hint")}>
              <Input
                value={l}
                autoFocus
                placeholder="de"
                className="font-mono"
                onChange={(e) => setL(e.target.value.trim())}
              />
            </F>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok}>
              {t("mk.add_locale")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

type View = "desktop" | "mobile" | "text";

/** Who the preview renders for: a `usr_` id or an app user id, plus sample vars and event (JSON). */
export interface PreviewAs {
  user: string;
  vars: string;
  event: string;
}

const parseObj = (s: string): Record<string, unknown> | undefined => {
  if (!s.trim()) return undefined;
  try {
    const v = JSON.parse(s);
    return v && typeof v === "object" && !Array.isArray(v) ? v : undefined;
  } catch {
    return undefined;
  }
};

/** The render inputs of a preview or test send for `as`. */
export function renderInput(as: PreviewAs, locale: string, content: TemplateContent) {
  const user = as.user.trim();
  return {
    locale,
    content,
    ...(user ? (user.startsWith("usr_") ? { user_id: user } : { app_id: user }) : {}),
    ...(parseObj(as.vars) ? { vars: parseObj(as.vars) } : {}),
    ...(parseObj(as.event) ? { event: parseObj(as.event) } : {}),
  };
}

export function TemplatePreview({
  template: tpl,
  draft,
  locale,
  as,
  setAs,
}: {
  template: Template;
  draft: TemplateContent;
  locale: string;
  as: PreviewAs;
  setAs: (a: PreviewAs) => void;
}) {
  const { project, env } = useScope();
  const [view, setView] = useState<View>("desktop");
  const input = useDebounced(renderInput(as, locale, draft), 400);
  const enabled = can(project, "messaging:write") && Object.keys(draft.locales ?? {}).length > 0;
  const q = useOpQuery<Preview>(
    "templates.render_preview",
    { env_id: env.id, key: tpl.key, ...input },
    { enabled, placeholderData: (prev) => prev, staleTime: Number.POSITIVE_INFINITY },
  );
  const p = q.data;
  const email = tpl.channel === "email";
  const badJson = (s: string) => s.trim() !== "" && parseObj(s) === undefined;

  return (
    <Panel className="flex min-w-0 flex-col">
      <div className="flex flex-wrap items-center justify-between gap-2 border-b px-3 py-2">
        <div className="flex min-w-0 items-center gap-2">
          <Input
            aria-label={t("mk.preview_as")}
            placeholder={t("mk.preview_as_placeholder")}
            value={as.user}
            className="h-7 w-56 font-mono text-meta"
            onChange={(e) => setAs({ ...as, user: e.target.value })}
          />
        </div>
        {email && (
          <Tabs value={view} onValueChange={(v) => setView(v as View)}>
            <TabsList variant="segmented" aria-label={t("mk.preview_view")}>
              <TabsTab value="desktop" aria-label={t("mk.view_desktop")}>
                <Monitor aria-hidden />
              </TabsTab>
              <TabsTab value="mobile" aria-label={t("mk.view_mobile")}>
                <Smartphone aria-hidden />
              </TabsTab>
              <TabsTab value="text">{t("mk.view_text")}</TabsTab>
            </TabsList>
          </Tabs>
        )}
      </div>
      <div className="border-b px-3 py-2">
        <Disclosure title={t("mk.sample_data")}>
          <div className="grid gap-3 pt-2 sm:grid-cols-2">
            <SampleField
              label={t("mk.sample_vars")}
              value={as.vars}
              bad={badJson(as.vars)}
              onChange={(v) => setAs({ ...as, vars: v })}
            />
            <SampleField
              label={t("mk.sample_event")}
              value={as.event}
              bad={badJson(as.event)}
              onChange={(v) => setAs({ ...as, event: v })}
            />
          </div>
        </Disclosure>
      </div>
      {!enabled ? (
        <p className="p-4 text-body text-muted-foreground">{t("mk.preview_needs_write")}</p>
      ) : !p ? (
        <div className="p-4">
          <Skeleton className="h-[30rem] w-full" />
        </div>
      ) : (
        <div
          className={cn("flex min-w-0 flex-col transition-opacity", q.isFetching && "opacity-70")}
        >
          {(p.subject || p.preheader) && (
            <div className="flex min-w-0 flex-col gap-0.5 border-b px-4 py-3">
              {p.subject && <span className="truncate font-medium text-body">{p.subject}</span>}
              {p.preheader && (
                <span className="truncate text-meta text-muted-foreground">{p.preheader}</span>
              )}
            </div>
          )}
          {p.errors.length > 0 && (
            <ul className="flex flex-col gap-1 border-b px-4 py-3 text-meta text-destructive-foreground">
              {p.errors.map((e) => (
                <li key={`${e.part}-${e.message}`}>
                  {e.part ? `${partLabel(e.part)}: ` : ""}
                  {e.message}
                </li>
              ))}
            </ul>
          )}
          {p.unknown_vars > 0 && (
            <p className="flex items-center gap-1.5 border-b px-4 py-2 text-meta text-warning-foreground">
              <TriangleAlert aria-hidden className="size-3 shrink-0" />
              {t("mk.unknown_vars", { n: p.unknown_vars })}
            </p>
          )}
          <PreviewBody preview={p} view={email ? view : "text"} />
        </div>
      )}
    </Panel>
  );
}

function SampleField({
  label,
  value,
  bad,
  onChange,
}: {
  label: string;
  value: string;
  bad: boolean;
  onChange: (v: string) => void;
}): ReactNode {
  return (
    <F label={label}>
      <CodeEditor
        label={label}
        language="json"
        value={value}
        onChange={onChange}
        grow={{ min: 96, max: 220 }}
      />
      {bad && <p className="text-meta text-destructive-foreground">{t("mk.bad_json")}</p>}
    </F>
  );
}

function PreviewBody({ preview: p, view }: { preview: Preview; view: View }) {
  if (p.data != null && !p.html && !p.text)
    return (
      <div className="p-4">
        <JsonInspector label={t("mk.preview_frame")} value={p.data} />
      </div>
    );
  if (view === "text" || !p.html)
    return (
      <pre className="max-h-[36rem] min-h-40 overflow-auto whitespace-pre-wrap break-words p-4 font-mono text-mono">
        {p.text ?? ""}
      </pre>
    );
  return <PreviewFrame key={view} html={p.html} view={view} />;
}

/** The rendered HTML, as tall as the message (at least 16rem), so a short email leaves no empty frame. */
function PreviewFrame({ html, view }: { html: string; view: View }) {
  const [height, setHeight] = useState<number | null>(null);
  return (
    <div className="flex justify-center bg-muted/40 p-4">
      <iframe
        title={t("mk.preview_frame")}
        // no scripts, forms or navigation inside a rendered message; same origin only so the height can be read
        sandbox="allow-same-origin"
        srcDoc={previewDoc(html)}
        onLoad={(e) => {
          const doc = e.currentTarget.contentDocument;
          // the body's bottom, not the document's scrollHeight (that is never below the frame's own height)
          setHeight(doc?.body ? Math.ceil(doc.body.getBoundingClientRect().bottom) + 8 : null);
        }}
        style={height ? { height: Math.max(height, 256) } : undefined}
        className={cn(
          "rounded-lg border",
          !height && "h-[36rem]",
          view === "mobile" ? "w-[375px] max-w-full" : "w-full",
        )}
      />
    </div>
  );
}
