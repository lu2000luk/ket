// One managed prompt (08 §2.5 `/ai/prompts/$promptId`, 04 §15, §8.2): the version shown (`?v=`, default latest)
// as an editable template (role + content per message, `{{variables}}`, the cached-prefix breakpoints, model and
// params) saved as the next immutable version (ai_prompts.create_version, its cached-prefix warnings shown), a
// render preview with the template's variables (ai_prompts.render), and in the sidebar this env's labels (point a
// label at the shown version, roll back, remove) and the version history. A basic prompt (04 §15.1, owner item 3k)
// shows its text in a plain editor and the placeholder that includes it in a system prompt instead; the `⋯` menu
// converts between the two types (ai_prompts.update) behind a warning.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { ArrowLeftRight, Plus, RotateCcw, Trash2, TriangleAlert } from "lucide-react";
import { type FormEvent, useState } from "react";
import { ModelCombobox } from "@/components/ai/model-combobox";
import { Ago, aiBase, CodeBlock, DetailLayout, Mono } from "@/components/ai-obs/parts";
import { Choice, Confirm } from "@/components/data/parts";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { ListSkeleton, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CopyValue } from "@/components/ui/copy-value";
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
import { MenuItem } from "@/components/ui/menu";
import { Textarea } from "@/components/ui/textarea";
import {
  type Prompt,
  type PromptLabel,
  type PromptVersion,
  promptPlaceholder,
  type TemplateMessage,
  templateVars,
} from "@/lib/ai-obs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpAll } from "@/lib/data";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/prompts/$promptId")({
  validateSearch: (s: Record<string, unknown>): { v?: number } =>
    Number.isInteger(Number(s.v)) && Number(s.v) > 0 ? { v: Number(s.v) } : {},
  component: PromptPage,
});

const ROLES = ["system", "user", "assistant"];

/** Parses the params textarea: an object, or the error message. */
export function parseParams(text: string): Record<string, unknown> | string {
  if (!text.trim()) return {};
  try {
    const v = JSON.parse(text);
    return v && typeof v === "object" && !Array.isArray(v) ? v : t("aio.params_object");
  } catch {
    return t("aio.params_json");
  }
}

function PromptPage() {
  const { org, project, env } = Route.useRouteContext();
  const { promptId } = Route.useParams();
  const { v } = Route.useSearch();
  const base = aiBase(org, project, env);
  const [convert, setConvert] = useState(false);
  const q = useOpQuery<{ prompt?: Prompt; version?: PromptVersion | null }>("ai_prompts.get", {
    project_id: project.id,
    prompt: promptId,
    ...(v ? { version: v } : {}),
  });
  const versions = useOpAll<{ versions?: PromptVersion[] }>("ai_prompts.list_versions", {
    project_id: project.id,
    prompt: promptId,
    limit: 100,
  });

  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data?.prompt) return <PageSkeleton />;
  const p = q.data.prompt;
  const version = q.data.version ?? null;
  const canWrite = can(project, "ai:write");
  const basic = p.type === "basic";

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("aio.prompts_title"), href: `${base}/prompts` }, { label: p.slug }]}
        title={<span className="font-mono">{p.slug}</span>}
        description={p.description ?? undefined}
        overflow={
          canWrite ? (
            <MenuItem onClick={() => setConvert(true)}>
              <ArrowLeftRight aria-hidden />
              {basic ? t("aio.convert_to_managed") : t("aio.convert_to_basic")}
            </MenuItem>
          ) : undefined
        }
        meta={
          <>
            <span>{basic ? t("aio.prompt_basic") : t("aio.prompt_managed")}</span>
            <span className="tabular-nums">
              {t("aio.n_versions", { n: p.latest_version ?? 0 })}
            </span>
            <span>
              {t("aio.updated")} <Ago iso={p.updated_at} />
            </span>
          </>
        }
      />
      <DetailLayout
        main={
          basic ? (
            <>
              <BasicEditor
                key={version?.id ?? "new"}
                prompt={p}
                version={version}
                projectId={project.id}
                canWrite={canWrite}
              />
              <UseBasic
                slug={p.slug}
                labels={(p.labels ?? []).filter((l) => l.env_id === env.id)}
                versions={versions.data?.versions}
                projectId={project.id}
                env={env}
                settingsHref={`${base}/settings`}
              />
            </>
          ) : (
          <>
            <Editor
              key={version?.id ?? "new"}
              prompt={p}
              version={version}
              projectId={project.id}
              canWrite={canWrite}
            />
            {version && (
              <Preview key={`r-${version.id}`} envId={env.id} slug={p.slug} version={version} />
            )}
          </>
          )
        }
        side={
          <>
            <Labels
              prompt={p}
              version={version}
              envId={env.id}
              envName={env.name}
              canWrite={canWrite}
            />
            <History versions={versions} shown={version?.number} basic={basic} />
          </>
        }
      />
      <ConvertDialog
        open={convert}
        onOpenChange={setConvert}
        prompt={p}
        projectId={project.id}
      />
    </Page>
  );
}

/** A version's text as a basic prompt sees it: its content, else its system messages (an older managed version). */
function versionText(v: PromptVersion | null): string {
  if (!v) return "";
  if (v.content != null) return v.content;
  const sys = (v.template ?? []).filter((m) => m.role === "system" || m.role === "developer");
  return (sys.length ? sys : (v.template ?? [])).map((m) => m.content).join("\n\n");
}

function BasicEditor({
  prompt,
  version,
  projectId,
  canWrite,
}: {
  prompt: Prompt;
  version: PromptVersion | null;
  projectId: string;
  canWrite: boolean;
}) {
  const navigate = useNavigate();
  const initial = versionText(version);
  const [text, setText] = useState(initial);
  const save = useOpMutation<PromptVersion>("ai_prompts.create_version", {
    onSuccess: (nv) => {
      toast.success(t("aio.version_saved", { n: nv.number }));
      void navigate({ to: ".", search: { v: nv.number } as never });
    },
    onError: (e) => toast.error(e),
  });
  const dirty = text !== initial && text.trim() !== "";
  return (
    <Section title={version ? t("aio.version_n", { n: version.number }) : t("aio.first_version")}>
      <form
        className="flex flex-col gap-3"
        onSubmit={(e) => {
          e.preventDefault();
          if (dirty) save.mutate({ project_id: projectId, prompt: prompt.slug, content: text });
        }}
      >
        <Textarea
          aria-label={t("aio.prompt_text")}
          className="font-mono text-mono"
          rows={14}
          value={text}
          readOnly={!canWrite}
          onChange={(e) => setText(e.target.value)}
        />
        <div className="flex flex-wrap items-center gap-3">
          {canWrite && (
            <>
              <Button type="submit" loading={save.isPending} disabled={!dirty}>
                {t("aio.save_version")}
              </Button>
              <span className="text-meta text-muted-foreground">
                {dirty
                  ? t("aio.save_version_hint", { n: (prompt.latest_version ?? 0) + 1 })
                  : t("aio.no_changes")}
              </span>
            </>
          )}
          <span className="ms-auto text-meta text-muted-foreground tabular-nums">
            {t("aio.text_n_chars", { n: text.length })}
          </span>
        </div>
      </form>
    </Section>
  );
}

/** The placeholder that includes the prompt (with a label of this env that points at a basic version), and whether this env expands it. */
function UseBasic({
  slug,
  labels,
  versions,
  projectId,
  env,
  settingsHref,
}: {
  slug: string;
  labels: PromptLabel[];
  versions?: PromptVersion[];
  projectId: string;
  env: { id: string; name: string };
  settingsHref: string;
}) {
  const mode = useOpQuery<{ effective?: string }>("ai_prompts.get_templating", {
    project_id: projectId,
    env_id: env.id,
  });
  // a label still on a managed version (after a conversion) fails the request like a missing one
  const usable = labels.filter((l) => !versions?.some((v) => v.number === l.version && v.model));
  const label = usable.find((l) => l.label === "production")?.label ?? usable[0]?.label;
  return (
    <Section title={t("aio.use_in_system")} bordered>
      <div className="flex flex-col gap-3 p-4">
        <CopyValue value={promptPlaceholder(slug, label)} />
        {!label && (
          <p className="text-meta text-muted-foreground">
            {t("aio.use_in_system_no_label", { env: env.name })}
          </p>
        )}
        {mode.data && mode.data.effective !== "on" && (
          <p className="text-meta text-muted-foreground">
            {t("aio.use_in_system_off", { env: env.name })}{" "}
            <Link to={settingsHref as "/"} className="text-foreground underline underline-offset-2">
              {t("aio.templating_settings")}
            </Link>
          </p>
        )}
      </div>
    </Section>
  );
}

function ConvertDialog({
  open,
  onOpenChange,
  prompt,
  projectId,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  prompt: Prompt;
  projectId: string;
}) {
  const navigate = useNavigate();
  const toBasic = prompt.type !== "basic";
  const [model, setModel] = useState("");
  const needsModel = !toBasic && (prompt.latest_version ?? 0) > 0;
  const convert = useOpMutation<Prompt>("ai_prompts.update", {
    onSuccess: (r) => {
      toast.success(
        t("aio.converted", { type: toBasic ? t("aio.prompt_basic") : t("aio.prompt_managed") }),
        r.warnings?.join(" · "),
      );
      onOpenChange(false);
      void navigate({ to: ".", search: {} as never });
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form
          className="contents"
          onSubmit={(e) => {
            e.preventDefault();
            if (needsModel && !model.trim()) return;
            convert.mutate({
              project_id: projectId,
              prompt: prompt.slug,
              type: toBasic ? "basic" : "managed",
              ...(needsModel ? { model: model.trim() } : {}),
            });
          }}
        >
          <DialogHeader>
            <DialogTitle>
              {toBasic ? t("aio.convert_to_basic") : t("aio.convert_to_managed")}
            </DialogTitle>
            <DialogDescription>
              {toBasic
                ? t("aio.convert_basic_body", { slug: prompt.slug })
                : t("aio.convert_managed_body", { slug: prompt.slug })}
            </DialogDescription>
          </DialogHeader>
          {needsModel && (
            <DialogPanel>
              <Field>
                <FieldLabel>{t("aio.model")}</FieldLabel>
                <ModelCombobox
                  label={t("aio.model")}
                  value={model}
                  placeholder={t("aio.model_placeholder")}
                  onChange={setModel}
                />
              </Field>
            </DialogPanel>
          )}
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button
              type="submit"
              loading={convert.isPending}
              disabled={needsModel && !model.trim()}
            >
              {t("aio.convert")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function Editor({
  prompt,
  version,
  projectId,
  canWrite,
}: {
  prompt: Prompt;
  version: PromptVersion | null;
  projectId: string;
  canWrite: boolean;
}) {
  const navigate = useNavigate();
  const [messages, setMessages] = useState<TemplateMessage[]>(
    version?.template?.length ? version.template : [{ role: "user", content: "" }],
  );
  const [model, setModel] = useState(version?.model ?? "");
  const [breaks, setBreaks] = useState<number[]>(version?.cache_breakpoints ?? []);
  const [params, setParams] = useState(
    version?.params && Object.keys(version.params).length
      ? JSON.stringify(version.params, null, 2)
      : "",
  );
  const [warnings, setWarnings] = useState<string[]>(version?.warnings ?? []);
  const parsed = parseParams(params);
  const save = useOpMutation<PromptVersion>("ai_prompts.create_version", {
    onSuccess: (nv) => {
      setWarnings(nv.warnings ?? []);
      toast.success(t("aio.version_saved", { n: nv.number }));
      void navigate({ to: ".", search: { v: nv.number } as never });
    },
    onError: (e) => toast.error(e),
  });
  const vars = templateVars(messages);
  const dirty =
    JSON.stringify(messages) !== JSON.stringify(version?.template ?? []) ||
    model !== (version?.model ?? "") ||
    JSON.stringify(breaks) !== JSON.stringify(version?.cache_breakpoints ?? []) ||
    (typeof parsed === "object" &&
      JSON.stringify(parsed) !== JSON.stringify(version?.params ?? {}));

  const update = (i: number, m: Partial<TemplateMessage>) =>
    setMessages(messages.map((x, j) => (j === i ? { ...x, ...m } : x)));
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (typeof parsed === "string" || !model.trim()) return;
    save.mutate({
      project_id: projectId,
      prompt: prompt.slug,
      template: messages,
      model: model.trim(),
      params: parsed,
      cache_breakpoints: breaks.filter((b) => b < messages.length),
    });
  };

  return (
    <Section
      title={version ? t("aio.version_n", { n: version.number }) : t("aio.first_version")}
      description={t("aio.editor_body")}
    >
      <form onSubmit={submit} className="flex flex-col gap-4">
        {warnings.length > 0 && (
          <Alert variant="warning">
            <TriangleAlert aria-hidden />
            <AlertTitle>{t("aio.cache_warnings")}</AlertTitle>
            <AlertDescription>
              <ul className="list-disc ps-4">
                {warnings.map((w) => (
                  <li key={w}>{w}</li>
                ))}
              </ul>
            </AlertDescription>
          </Alert>
        )}
        <Panel>
          <ol className="flex flex-col">
            {messages.map((m, i) => (
              <li
                // biome-ignore lint/suspicious/noArrayIndexKey: template messages are positional
                key={i}
                className={cn(
                  "flex flex-col gap-2 p-4 not-last:border-b",
                  breaks.includes(i) && "border-b-2 border-b-brand/60 border-dashed",
                )}
              >
                <div className="flex flex-wrap items-center gap-2">
                  <Choice
                    label={t("aio.role")}
                    value={m.role}
                    options={ROLES.map((r) => ({ value: r, label: r }))}
                    onChange={(role) => update(i, { role })}
                    className="min-w-28"
                  />
                  <Label className="flex font-normal items-center gap-2 text-meta text-muted-foreground">
                    <Checkbox
                      checked={breaks.includes(i)}
                      disabled={!canWrite}
                      onCheckedChange={(on) =>
                        setBreaks(
                          on ? [...breaks, i].sort((a, b) => a - b) : breaks.filter((b) => b !== i),
                        )
                      }
                    />
                    {t("aio.ends_cached_prefix")}
                  </Label>
                  {messages.length > 1 && canWrite && (
                    <Button
                      type="button"
                      size="icon-xs"
                      variant="ghost"
                      className="ms-auto"
                      aria-label={t("aio.remove_message", { n: i + 1 })}
                      onClick={() => {
                        setMessages(messages.filter((_, j) => j !== i));
                        setBreaks(breaks.filter((b) => b !== i).map((b) => (b > i ? b - 1 : b)));
                      }}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </div>
                <Textarea
                  aria-label={t("aio.message_n", { n: i + 1, role: m.role })}
                  className="font-mono text-mono"
                  rows={Math.min(12, Math.max(3, m.content.split("\n").length + 1))}
                  value={m.content}
                  readOnly={!canWrite}
                  onChange={(e) => update(i, { content: e.target.value })}
                />
              </li>
            ))}
          </ol>
          {canWrite && (
            <div className="border-t p-2">
              <Button
                type="button"
                size="sm"
                variant="ghost"
                onClick={() =>
                  setMessages([
                    ...messages,
                    { role: messages.at(-1)?.role === "user" ? "assistant" : "user", content: "" },
                  ])
                }
              >
                <Plus aria-hidden />
                {t("aio.add_message")}
              </Button>
            </div>
          )}
        </Panel>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("aio.model")}</FieldLabel>
            <ModelCombobox
              label={t("aio.model")}
              value={model}
              disabled={!canWrite}
              placeholder={t("aio.model_placeholder")}
              onChange={setModel}
            />
            <FieldDescription>
              {vars.length
                ? t("aio.variables_found", { list: vars.map((x) => `{{${x}}}`).join(", ") })
                : t("aio.no_variables")}
            </FieldDescription>
          </Field>
          <Field>
            <FieldLabel>
              {t("aio.params")} <span className="text-muted-foreground">{t("aio.optional")}</span>
            </FieldLabel>
            <Textarea
              rows={3}
              className="font-mono text-mono"
              value={params}
              readOnly={!canWrite}
              placeholder='{"temperature": 0.2}'
              aria-invalid={typeof parsed === "string" || undefined}
              onChange={(e) => setParams(e.target.value)}
            />
            {typeof parsed === "string" && (
              <FieldDescription className="text-destructive-foreground">{parsed}</FieldDescription>
            )}
          </Field>
        </div>
        {canWrite && (
          <div className="flex items-center gap-3">
            <Button
              type="submit"
              loading={save.isPending}
              disabled={!dirty || !model.trim() || typeof parsed === "string"}
            >
              {t("aio.save_version")}
            </Button>
            <span className="text-meta text-muted-foreground">
              {dirty
                ? t("aio.save_version_hint", { n: (prompt.latest_version ?? 0) + 1 })
                : t("aio.no_changes")}
            </span>
          </div>
        )}
      </form>
    </Section>
  );
}

function Preview({
  envId,
  slug,
  version,
}: {
  envId: string;
  slug: string;
  version: PromptVersion;
}) {
  const vars = templateVars(version.template ?? []);
  const [values, setValues] = useState<Record<string, string>>({});
  const render = useOpMutation<{ messages?: unknown[]; model?: string }>("ai_prompts.render", {
    onError: (e) => toast.error(e),
  });
  return (
    <Section title={t("aio.preview")} bordered>
      <form
        className="flex flex-col gap-4 p-4"
        onSubmit={(e) => {
          e.preventDefault();
          render.mutate({
            env_id: envId,
            prompt: slug,
            version: version.number,
            variables: values,
          });
        }}
      >
        {vars.length > 0 && (
          <div className="grid gap-3 sm:grid-cols-2">
            {vars.map((name) => (
              <Field key={name}>
                <FieldLabel className="font-mono text-mono">{name}</FieldLabel>
                <Input
                  size="sm"
                  value={values[name] ?? ""}
                  onChange={(e) => setValues({ ...values, [name]: e.target.value })}
                />
              </Field>
            ))}
          </div>
        )}
        <Button
          type="submit"
          size="sm"
          variant="outline"
          className="self-start"
          loading={render.isPending}
        >
          {t("aio.render")}
        </Button>
        {render.data && (
          <CodeBlock
            value={render.data.messages ?? []}
            label={t("aio.rendered_messages")}
            maxHeight="20rem"
          />
        )}
      </form>
    </Section>
  );
}

function Labels({
  prompt,
  version,
  envId,
  envName,
  canWrite,
}: {
  prompt: Prompt;
  version: PromptVersion | null;
  envId: string;
  envName: string;
  canWrite: boolean;
}) {
  const here = (prompt.labels ?? []).filter((l) => l.env_id === envId);
  const [name, setName] = useState("production");
  const [remove, setRemove] = useState<PromptLabel | null>(null);
  const base = { env_id: envId, prompt: prompt.slug };
  const set = useOpMutation("ai_prompts.set_label", {
    onSuccess: () => toast.success(t("aio.label_moved", { label: name, n: version?.number ?? 0 })),
    onError: (e) => toast.error(e),
  });
  const rollback = useOpMutation<PromptLabel>("ai_prompts.rollback_label", {
    onSuccess: (l) =>
      toast.success(t("aio.label_rolled_back", { label: l.label ?? "", n: l.version ?? 0 })),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("ai_prompts.delete_label", {
    onSuccess: () => setRemove(null),
    onError: (e) => toast.error(e),
  });
  return (
    <Panel className="flex flex-col gap-3 p-4">
      <h2 className="text-section">{t("aio.labels_in", { env: envName })}</h2>
      {here.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("aio.no_labels")}</p>
      ) : (
        <ul className="flex flex-col divide-y">
          {here.map((l) => (
            <li key={l.label} className="flex items-center gap-2 py-2">
              <span className="min-w-0 flex-1 truncate font-medium">{l.label}</span>
              <StatusBadge
                tone={l.version === version?.number ? "brand" : "neutral"}
                label={`v${l.version}`}
              />
              {canWrite && (
                <>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("aio.rollback_label", { label: l.label ?? "" })}
                    title={t("aio.rollback_label", { label: l.label ?? "" })}
                    disabled={!l.previous_version_id}
                    onClick={() => rollback.mutate({ ...base, label: l.label })}
                  >
                    <RotateCcw aria-hidden />
                  </Button>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("aio.remove_label", { label: l.label ?? "" })}
                    title={t("aio.remove_label", { label: l.label ?? "" })}
                    onClick={() => setRemove(l)}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </>
              )}
            </li>
          ))}
        </ul>
      )}
      {canWrite && version && (
        <form
          className="flex items-end gap-2 border-t pt-3"
          onSubmit={(e) => {
            e.preventDefault();
            if (name.trim()) set.mutate({ ...base, label: name.trim(), version: version.number });
          }}
        >
          <Field className="min-w-0 flex-1">
            <FieldLabel>{t("aio.point_label", { n: version.number })}</FieldLabel>
            <Input size="sm" value={name} onChange={(e) => setName(e.target.value)} />
          </Field>
          <Button type="submit" size="sm" variant="outline" loading={set.isPending}>
            {t("aio.set")}
          </Button>
        </form>
      )}
      <Confirm
        open={!!remove}
        onOpenChange={(o) => !o && setRemove(null)}
        title={t("aio.remove_label", { label: remove?.label ?? "" })}
        description={t("aio.remove_label_body", { env: envName })}
        action={t("aio.remove")}
        loading={del.isPending}
        onConfirm={() => remove && del.mutate({ ...base, label: remove.label })}
      />
    </Panel>
  );
}

function History({
  versions,
  shown,
  basic,
}: {
  versions: {
    data?: { versions?: PromptVersion[] };
    isError: boolean;
    error: unknown;
    refetch: () => unknown;
  };
  shown?: number;
  basic?: boolean;
}) {
  const navigate = useNavigate();
  const list = versions.data?.versions;
  return (
    <Panel className="flex flex-col gap-2 p-4">
      <h2 className="text-section">{t("aio.history")}</h2>
      {versions.isError ? (
        <QueryError error={versions.error} retry={() => versions.refetch()} className="" />
      ) : !list ? (
        <ListSkeleton rows={4} />
      ) : (
        <ol className="-mx-2 flex flex-col">
          <li
            aria-hidden
            className="flex items-center gap-2 px-2 pb-1 text-micro text-muted-foreground"
          >
            <span className="w-8 shrink-0" />
            <span className="min-w-0 flex-1">
              {basic ? t("aio.prompt_text") : t("aio.model")}
            </span>
            <span className="shrink-0">{t("aio.created")}</span>
          </li>
          {list.map((v) => (
            <li key={v.id}>
              <button
                type="button"
                aria-current={v.number === shown || undefined}
                onClick={() => void navigate({ to: ".", search: { v: v.number } as never })}
                className="flex w-full min-w-0 items-center gap-2 rounded-md px-2 py-1.5 text-start outline-none hover:bg-muted focus-visible:ring-2 focus-visible:ring-ring aria-[current]:bg-muted"
              >
                <span className="w-8 shrink-0 font-medium tabular-nums">v{v.number}</span>
                {v.model ? (
                  <Mono className="min-w-0 flex-1 text-muted-foreground" copy={false}>
                    {v.model}
                  </Mono>
                ) : (
                  <span className="min-w-0 flex-1 truncate text-meta text-muted-foreground">
                    {versionText(v)}
                  </span>
                )}
                {(v.warnings?.length ?? 0) > 0 && (
                  <TriangleAlert
                    aria-label={t("aio.cache_warnings")}
                    className="size-3.5 text-warning"
                  />
                )}
                <Ago iso={v.inserted_at} className="shrink-0 text-meta text-muted-foreground" />
              </button>
            </li>
          ))}
        </ol>
      )}
    </Panel>
  );
}
