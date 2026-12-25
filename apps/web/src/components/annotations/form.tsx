// The annotation form (22 §22), comment-sized: the text first, where it shows under it, the rest behind chips. Enter
// saves, Shift+Enter is a new line. The lane's popover and the dialog both draw it.
import { useQueryClient } from "@tanstack/react-query";
import { type KeyboardEvent, useId, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { type Annotation, COLORS, colorVar, fromLocalInput, toLocalInput } from "@/lib/annotations";
import { invalidateOp, type OpInput, useApi, useOpMutation } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import type { AnnotationDraft, AnnotationsHere } from "./context";

const TAG = /^[^\p{Cc}"\\]{1,64}$/u;
const MAX_TAGS = 20;
const MAX_TEXT = 1000;

export interface FormState {
  text: string;
  start: string;
  end: string;
  scope: Annotation["scope"];
  env: string;
  tags: string;
  url: string;
  color: string;
}

/** The Op's input, or the first field that is wrong and why. */
export function toInput(
  f: FormState,
): { input: OpInput } | { field: keyof FormState; error: string } {
  const text = f.text.trim();
  if (!text) return { field: "text", error: t("ann.text_required") };
  const starts_at = fromLocalInput(f.start);
  if (!starts_at) return { field: "start", error: t("ann.bad_start") };
  const ends_at = f.end ? fromLocalInput(f.end) : null;
  if (f.end && (!ends_at || ends_at <= starts_at)) return { field: "end", error: t("ann.bad_end") };
  const tags = [
    ...new Set(
      f.tags
        .split(",")
        .map((x) => x.trim())
        .filter(Boolean),
    ),
  ];
  if (tags.length > MAX_TAGS)
    return { field: "tags", error: t("ann.too_many_tags", { n: tags.length }) };
  if (!tags.every((x) => TAG.test(x))) return { field: "tags", error: t("ann.bad_tag") };
  const url = f.url.trim();
  if (url && !/^https?:\/\/[^\s/]/i.test(url)) return { field: "url", error: t("ann.bad_link") };
  return {
    input: { text, starts_at, ends_at, env_id: f.env || null, tags, url: url || null },
  };
}

export function AnnotationForm({
  here,
  of,
  onText,
  onDone,
  className,
}: {
  here: AnnotationsHere;
  /** what a new one starts from, or the annotation to edit */
  of: (AnnotationDraft & { text?: string }) | Annotation;
  /** the text as it is typed (the lane keeps it when its popover closes by accident) */
  onText?: (text: string) => void;
  onDone: (saved: boolean) => void;
  className?: string;
}) {
  const api = useApi();
  const qc = useQueryClient();
  const id = useId();
  const box = useRef<HTMLFormElement>(null);
  const editing = "id" in of ? of : null;
  const draft = editing ? {} : (of as AnnotationDraft & { text?: string });
  const [ids] = useState(() => ({
    dashboard:
      editing?.scope === "dashboard"
        ? (editing.scope_id ?? undefined)
        : (draft.dashboardId ?? here.dashboardId),
    insight:
      editing?.scope === "insight"
        ? (editing.scope_id ?? undefined)
        : (draft.insightId ?? here.insightId),
  }));
  const [f, setF] = useState<FormState>(() => ({
    text: editing?.text ?? draft.text ?? "",
    start: toLocalInput(editing?.starts_at ?? draft.starts_at ?? new Date().toISOString()),
    end: of.ends_at ? toLocalInput(of.ends_at) : "",
    scope: editing?.scope ?? (ids.dashboard ? "dashboard" : ids.insight ? "insight" : "project"),
    env: editing ? (editing.env_id ?? "") : here.env.id,
    tags: editing?.tags.join(", ") ?? "",
    url: editing?.url ?? "",
    color: editing?.color ?? "",
  }));
  const [problem, setProblem] = useState<{ field?: keyof FormState; error: string } | null>(null);
  const save = useOpMutation<Annotation>(editing ? "annotations.update" : "annotations.create");
  const set = (patch: Partial<FormState>) => {
    setF((cur) => ({ ...cur, ...patch }));
    setProblem(null);
    if (patch.text !== undefined) onText?.(patch.text);
  };

  const submit = () => {
    if (save.isPending) return;
    const r = toInput(f);
    if ("error" in r) {
      setProblem(r);
      // the field may still be behind its chip
      requestAnimationFrame(() =>
        box.current?.querySelector<HTMLElement>(`[name=${r.field}]`)?.focus(),
      );
      return;
    }
    const scope_id = f.scope === "project" ? undefined : ids[f.scope];
    // datetime-local holds minutes: an untouched time keeps its seconds
    const kept = (field: "start" | "end", iso: string | null | undefined) =>
      iso && toLocalInput(iso) === f[field] ? iso : undefined;
    const starts_at = kept("start", of.starts_at) ?? r.input.starts_at;
    const ends_at = kept("end", of.ends_at) ?? r.input.ends_at;
    save.mutate(
      {
        ...r.input,
        starts_at,
        ends_at,
        project_id: here.project.id,
        ...(editing ? { id: editing.id } : {}),
        scope: f.scope,
        ...(scope_id ? { scope_id } : {}),
        ...(f.color ? { color: f.color } : {}),
      },
      {
        onSuccess: (a) => {
          onDone(true);
          if (editing) toast.success(t("ann.saved"));
          else
            toast.undo(t("ann.added"), () =>
              api.op("annotations.delete", { project_id: a.project_id, id: a.id }).then(
                () => invalidateOp(qc, "annotations.delete", { project_id: a.project_id }),
                (e) => void toast.error(e),
              ),
            );
        },
        onError: (e) => setProblem({ error: errorMessage(e) }),
      },
    );
  };
  const onKeyDown = (e: KeyboardEvent) => {
    if (e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing) return;
    e.preventDefault();
    submit();
  };

  const scopes = (["dashboard", "insight", "project"] as const).filter(
    (s) => s === "project" || ids[s],
  );
  const known = !f.env || here.project.environments.some((e) => e.id === f.env);
  const bad = (field: keyof FormState) => ({
    "aria-invalid": problem?.field === field || undefined,
    "aria-describedby": problem?.field === field ? `${id}-problem` : undefined,
  });
  return (
    <form
      ref={box}
      noValidate
      className={cn("flex min-w-0 flex-col gap-3", className)}
      onSubmit={(e) => {
        e.preventDefault();
        submit();
      }}
    >
      <Textarea
        name="text"
        aria-label={t("ann.text")}
        placeholder={t("ann.text_placeholder")}
        value={f.text}
        maxLength={MAX_TEXT}
        rows={2}
        autoFocus
        onChange={(e) => set({ text: e.target.value })}
        onKeyDown={onKeyDown}
        {...bad("text")}
      />
      <div className="flex flex-wrap gap-2">
        {(scopes.length > 1 || editing) && (
          <Choice
            size="sm"
            label={t("ann.scope")}
            value={f.scope}
            options={scopes.map((s) => ({
              value: s,
              label: t(`ann.scope_here.${s}` as MessageKey),
            }))}
            onChange={(scope) => set({ scope: scope as FormState["scope"] })}
            className="min-w-0 flex-1"
          />
        )}
        <Choice
          size="sm"
          label={t("ann.env")}
          // a select has no empty value
          value={f.env || "all"}
          options={[
            { value: "all", label: t("ann.env_all") },
            ...here.project.environments.map((e) => ({ value: e.id, label: e.name })),
            ...(known ? [] : [{ value: f.env, label: t("ann.env_other") }]),
          ]}
          onChange={(v) => set({ env: v === "all" ? "" : v })}
          className="min-w-0 flex-1"
        />
      </div>
      <div className="flex flex-col gap-1">
        <Label htmlFor={`${id}-start`} className="text-meta text-muted-foreground">
          {t("ann.starts")}
        </Label>
        <Input
          id={`${id}-start`}
          name="start"
          type="datetime-local"
          size="sm"
          value={f.start}
          onChange={(e) => set({ start: e.target.value })}
          {...bad("start")}
        />
      </div>
      <OptionalFields>
        <OptionalField label={t("ann.ends")} set={!!f.end}>
          <div className="flex flex-col gap-1">
            <Label htmlFor={`${id}-end`} className="text-meta text-muted-foreground">
              {t("ann.ends")}
            </Label>
            <Input
              id={`${id}-end`}
              name="end"
              type="datetime-local"
              size="sm"
              value={f.end}
              onChange={(e) => set({ end: e.target.value })}
              {...bad("end")}
            />
          </div>
        </OptionalField>
        <OptionalField label={t("ann.tags")} set={!!f.tags}>
          <div className="flex flex-col gap-1">
            <Label htmlFor={`${id}-tags`} className="text-meta text-muted-foreground">
              {t("ann.tags")}
            </Label>
            <Input
              id={`${id}-tags`}
              name="tags"
              size="sm"
              value={f.tags}
              placeholder={t("ann.tags_placeholder")}
              onChange={(e) => set({ tags: e.target.value })}
              {...bad("tags")}
            />
          </div>
        </OptionalField>
        <OptionalField label={t("ann.link")} set={!!f.url}>
          <div className="flex flex-col gap-1">
            <Label htmlFor={`${id}-url`} className="text-meta text-muted-foreground">
              {t("ann.link")}
            </Label>
            <Input
              id={`${id}-url`}
              name="url"
              size="sm"
              inputMode="url"
              value={f.url}
              placeholder="https://"
              onChange={(e) => set({ url: e.target.value })}
              {...bad("url")}
            />
          </div>
        </OptionalField>
        <OptionalField label={t("ann.color")} set={!!editing}>
          <fieldset className="flex items-center gap-1.5">
            <legend className="sr-only">{t("ann.color")}</legend>
            {COLORS.map((c, i) => (
              <button
                key={c}
                type="button"
                aria-label={t("ann.color_n", { n: i + 1 })}
                aria-pressed={f.color === c}
                className="press size-5 rounded-full border-2 border-popover outline-2 outline-transparent outline-offset-0 focus-visible:ring-2 focus-visible:ring-ring aria-pressed:outline-(--c)"
                style={{ background: colorVar(c), "--c": colorVar(c) } as React.CSSProperties}
                onClick={() => set({ color: f.color === c && !editing ? "" : c })}
              />
            ))}
          </fieldset>
        </OptionalField>
      </OptionalFields>
      {problem && (
        <p id={`${id}-problem`} role="alert" className="text-destructive-foreground text-meta">
          {problem.error}
        </p>
      )}
      <div className="flex justify-end gap-2">
        <Button type="button" size="sm" variant="ghost" onClick={() => onDone(false)}>
          {t("ann.cancel")}
        </Button>
        <Button type="submit" size="sm" loading={save.isPending}>
          {t("ann.save")}
        </Button>
      </div>
    </form>
  );
}
