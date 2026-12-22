// The survey question editor (owner item 3h, 06 §3.5; after Tally, Typeform and Formbricks): the full width, the
// questions as a drag-reorderable list beside a live preview (the real `@ket/ui` survey renderer). One question is
// open at a time: its prompt is edited inline, its type and per-type options (scale range and labels, choices with
// drag, Other and None, stars) sit below, and the rare parts (logic, sentiment options, placeholder) behind chips.
// Ids are derived from the prompt while a question is new and shown in a chip. "Add question" is one menu of types
// with icons. A sticky save bar appears while there are unsaved changes. "Look" picks the survey's UI Kit template
// and input kit (19 §9.2): the preview renders with them, and the kit's custom input types join "Add question"
// with a settings form generated from their settings schema.
import {
  AlignLeft,
  ArrowDown,
  ArrowRight,
  ArrowUp,
  CircleAlert,
  CircleDot,
  Copy,
  Gauge,
  GitBranch,
  GripVertical,
  Hash,
  ListChecks,
  type LucideIcon,
  Plus,
  Puzzle,
  Smile,
  Star,
  Trash2,
  X,
  Zap,
} from "lucide-react";
import { type FormEvent, useEffect, useMemo, useRef, useState } from "react";
import { Choice } from "@/components/data/parts";
import { OptionsEditor } from "@/components/feedback/parts";
import { SurveyPreview } from "@/components/feedback/survey-run";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Panel } from "@/components/page";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { Tip } from "@/components/ui/tooltip";
import { moveItem, useReorder } from "@/components/widgets/reorder";
import { useOpMutation, useOpQuery } from "@/lib/api";
import {
  type BuiltinType,
  type CustomType,
  choiceValues,
  cleanQuestion,
  fitLogic,
  idFromPrompt,
  isCustom,
  type JsonSchema,
  type LogicOp,
  type LogicRule,
  logicOps,
  newQuestion,
  nextQuestionId,
  opTakesValue,
  QUESTION_TYPES,
  type Question,
  type QuestionType,
  questionsProblem,
  type SentimentOption,
  type Survey,
  scaleOf,
  VALUE_RE,
} from "@/lib/feedback";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { valueFromLabel } from "@/lib/widgets";

/** A question in the editor: `_k` is a stable React key, `_auto` keeps deriving the id from the prompt. */
type Row = Question & { _k: string; _auto?: boolean };

export const TYPE_ICON: Record<BuiltinType, LucideIcon> = {
  nps: Gauge,
  csat: Smile,
  ces: Zap,
  rating: Star,
  single_choice: CircleDot,
  multi_choice: ListChecks,
  open_text: AlignLeft,
};

const PROBLEMS: Record<string, MessageKey> = {
  count: "fb.q_err_count",
  id: "fb.q_err_id",
  prompt: "fb.q_err_prompt",
  choices: "fb.q_err_choices",
  sentiment: "fb.q_err_sentiment",
  logic: "fb.q_err_logic",
};

let seq = 0;
const newKey = () => `k${++seq}`;

/** Points every rule that went to `from` at `to` (an id was renamed). */
const retarget = (rows: Row[], from: string, to: string): Row[] =>
  from === to
    ? rows
    : rows.map((r) =>
        r.logic?.some((x) => x.goto === from)
          ? { ...r, logic: r.logic.map((x) => (x.goto === from ? { ...x, goto: to } : x)) }
          : r,
      );

const iconOf = (type: QuestionType): LucideIcon => (isCustom(type) ? Puzzle : TYPE_ICON[type]);

/** A kit's custom types by name (`custom:<name>` without the prefix). */
type Customs = Record<string, CustomType>;

const typeLabel = (type: QuestionType, customs: Customs = {}) =>
  isCustom(type)
    ? (customs[type.slice(7)]?.label ?? type.slice(7))
    : t(`fb.qtype_${type}` as MessageKey);

interface UiItem {
  id: string;
  path: string;
  title?: string | null;
}
interface ItemVersion {
  output?: { kit_custom?: Customs };
}

const ENV = "__env";

/** The survey's UI Kit template and kit (19 §9.2): "Environment default" leaves the env's bindings in charge. */
function UiPicker({
  projectId,
  kind,
  label,
  value,
  onChange,
}: {
  projectId: string;
  kind: "survey" | "survey_kit";
  label: string;
  value?: string;
  onChange: (v: string | undefined) => void;
}) {
  const q = useOpQuery<{ items: UiItem[] }>("ui_kit.list", {
    project_id: projectId,
    kind,
    limit: 100,
  });
  const items = q.data?.items ?? [];
  const name = (i: UiItem) => i.title || i.path;
  return (
    <Field>
      <FieldLabel>{label}</FieldLabel>
      <Select
        items={[
          { value: ENV, label: t("fb.ui_env_default") },
          ...items.map((i) => ({ value: i.id, label: name(i) })),
        ]}
        value={value ?? ENV}
        onValueChange={(v) => onChange(v === ENV || v == null ? undefined : String(v))}
      >
        <SelectTrigger aria-label={label}>
          <SelectValue />
        </SelectTrigger>
        <SelectPopup>
          <SelectItem value={ENV}>{t("fb.ui_env_default")}</SelectItem>
          {items.map((i) => (
            <SelectItem key={i.id} value={i.id}>
              {name(i)}
            </SelectItem>
          ))}
        </SelectPopup>
      </Select>
    </Field>
  );
}

/** The custom input types of kit `kit` (its newest version), or of no kit. */
function useCustoms(projectId: string, kit?: string): Customs {
  const q = useOpQuery<{ versions?: ItemVersion[] }>(
    "ui_kit.get",
    { project_id: projectId, item: kit },
    { enabled: !!kit },
  );
  return (kit && q.data?.versions?.[0]?.output?.kit_custom) || {};
}

export function SurveyEditor({
  s,
  projectId,
  writable,
  defaults,
  look,
  onDirty,
}: {
  s: Survey;
  projectId: string;
  writable: boolean;
  /** told when unsaved edits appear or go ("Take test survey" runs the saved survey) */
  onDirty?: (dirty: boolean) => void;
  /** the env's sentiment options, the start of a question's own list */
  defaults: SentimentOption[];
  /** the env's widget look, for the preview */
  look?: import("@ket/ui/feedback").Look | null;
}) {
  const fresh = () => s.questions.map((q): Row => ({ ...q, _k: newKey() }));
  const [name, setName] = useState(s.name);
  const [description, setDescription] = useState(s.description ?? "");
  const [rows, setRawRows] = useState<Row[]>(fresh);
  const [template, setTemplate] = useState(s.ui?.template);
  const [kit, setKit] = useState(s.ui?.kit);
  const customs = useCustoms(projectId, kit);
  // every edit drops the logic rules it broke (a moved or deleted target, a removed choice or score)
  const setRows = (next: Row[] | ((rs: Row[]) => Row[])) =>
    setRawRows((rs) => fitLogic(typeof next === "function" ? next(rs) : next));
  const [active, setActive] = useState<string | undefined>(() => rows[0]?._k);
  const [focusKey, setFocusKey] = useState<string | null>(null);
  const [shown, setShown] = useState(false);
  // the stored choice values per question id: history, so they no longer follow their labels
  const saved = useMemo(
    () => new Map(s.questions.map((q) => [q.id, new Set(choiceValues(q))])),
    [s.questions],
  );
  const save = useOpMutation<Survey>("surveys.update", {
    onSuccess: () => toast.success(t("fb.saved")),
    onError: (e) => toast.error(e),
  });
  const problem = questionsProblem(rows);
  const dirty =
    JSON.stringify([name.trim(), description.trim(), rows.map(cleanQuestion), template, kit]) !==
    JSON.stringify([
      s.name,
      s.description ?? "",
      s.questions.map(cleanQuestion),
      s.ui?.template,
      s.ui?.kit,
    ]);
  const reorder = useReorder(rows, setRows);

  const patch = (k: string, p: Partial<Row>) =>
    setRows((rs) => {
      const i = rs.findIndex((r) => r._k === k);
      if (i < 0) return rs;
      let next = { ...rs[i], ...p };
      // a new question's id follows its prompt until the id is set by hand
      if (p.prompt !== undefined && next._auto) {
        const taken = new Set(rs.filter((r) => r._k !== k).map((r) => r.id));
        next = { ...next, id: idFromPrompt(p.prompt, taken, rs[i].id) };
      }
      const out = rs.map((r, j) => (j === i ? next : r));
      return retarget(out, rs[i].id, next.id);
    });

  const add = (type: QuestionType) => {
    const row: Row = { ...newQuestion(type, nextQuestionId(rows)), _k: newKey(), _auto: true };
    setRows((rs) => [...rs, row]);
    setActive(row._k);
    setFocusKey(row._k);
  };

  const duplicate = (k: string) => {
    const i = rows.findIndex((r) => r._k === k);
    const taken = new Set(rows.map((r) => r.id));
    const base = rows[i].id.slice(0, 28);
    let id = `${base}_2`;
    for (let n = 3; taken.has(id); n++) id = `${base}_${n}`;
    const copy: Row = { ...structuredClone(rows[i]), id, _k: newKey(), _auto: false };
    setRows([...rows.slice(0, i + 1), copy, ...rows.slice(i + 1)]);
    setActive(copy._k);
  };

  const remove = (k: string) => {
    const i = rows.findIndex((r) => r._k === k);
    if (active === k) setActive(rows[i + 1]?._k ?? rows[i - 1]?._k);
    const gone = rows[i];
    setRows(rows.filter((r) => r._k !== k));
    toast.undo(t("fb.q_removed", { n: i + 1 }), () =>
      setRows((rs) => [...rs.slice(0, i), gone, ...rs.slice(i)]),
    );
  };

  function submit(e: FormEvent) {
    e.preventDefault();
    setShown(true);
    if (problem) {
      if (problem.index >= 0) setActive(rows[problem.index]._k);
      return;
    }
    if (!name.trim()) return;
    save.mutate({
      project_id: projectId,
      id: s.id,
      name: name.trim(),
      description: description.trim() || null,
      questions: rows.map(cleanQuestion),
      ui: template || kit ? { template: template ?? null, kit: kit ?? null } : null,
    });
  }

  const discard = () => {
    const rs = fresh();
    setName(s.name);
    setDescription(s.description ?? "");
    setRows(rs);
    setTemplate(s.ui?.template);
    setKit(s.ui?.kit);
    setActive(rs[0]?._k);
    setShown(false);
  };

  useEffect(() => onDirty?.(dirty), [dirty, onDirty]);
  useEffect(() => () => onDirty?.(false), [onDirty]);
  const wide = useWide();

  const activeRow = rows.find((r) => r._k === active);
  return (
    <div className="flex min-w-0 flex-col gap-6 xl:grid xl:grid-cols-[minmax(0,1fr)_400px] xl:items-start">
      <form
        className="flex min-w-0 flex-col gap-4"
        onSubmit={submit}
        aria-label={t("fb.builder")}
        noValidate
      >
        <fieldset className="flex min-w-0 flex-col gap-4" disabled={!writable}>
          <Panel className="flex flex-col gap-3 p-4">
            <Field>
              <FieldLabel>{t("fb.survey_name")}</FieldLabel>
              <Input
                value={name}
                required
                maxLength={200}
                aria-invalid={(shown && !name.trim()) || undefined}
                onChange={(e) => setName(e.target.value)}
              />
            </Field>
            <OptionalFields>
              <OptionalField label={t("fb.survey_description")} set={!!s.description}>
                <Field>
                  <FieldLabel>{t("fb.survey_description")}</FieldLabel>
                  <Textarea
                    value={description}
                    rows={2}
                    maxLength={2000}
                    onChange={(e) => setDescription(e.target.value)}
                  />
                </Field>
              </OptionalField>
            </OptionalFields>
          </Panel>
          <Panel className="grid gap-3 p-4 sm:grid-cols-2" aria-label={t("fb.ui")}>
            <UiPicker
              projectId={projectId}
              kind="survey"
              label={t("fb.ui_template")}
              value={template}
              onChange={setTemplate}
            />
            <UiPicker
              projectId={projectId}
              kind="survey_kit"
              label={t("fb.ui_kit")}
              value={kit}
              onChange={setKit}
            />
          </Panel>
          <ol className="flex flex-col gap-2" data-reorder="" aria-label={t("fb.questions")}>
            {rows.map((r, i) => (
              <QuestionCard
                key={r._k}
                row={r}
                n={i + 1}
                total={rows.length}
                open={r._k === active}
                focus={focusKey === r._k}
                onFocused={() => setFocusKey(null)}
                writable={writable}
                later={rows.slice(i + 1)}
                stored={r._auto ? undefined : saved.get(r.id)}
                defaults={defaults}
                customs={customs}
                error={shown && problem?.index === i ? t(PROBLEMS[problem.problem]) : undefined}
                item={reorder.item(i)}
                handle={reorder.handle(i)}
                onOpen={() => setActive(r._k)}
                onChange={(p) => patch(r._k, p)}
                onDuplicate={() => duplicate(r._k)}
                onRemove={() => remove(r._k)}
                onMove={(by) => setRows((rs) => moveItem(rs, i, i + by))}
              />
            ))}
          </ol>
          {reorder.status}
        </fieldset>
        {shown && problem?.index === -1 && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {t(PROBLEMS.count)}
          </p>
        )}
        {writable && (
          <div>
            <Menu>
              <MenuTrigger
                render={<Button type="button" variant="outline" disabled={rows.length >= 20} />}
              >
                <Plus aria-hidden />
                {t("fb.add_question")}
              </MenuTrigger>
              <MenuPopup align="start">
                {QUESTION_TYPES.map((type) => {
                  const Icon = TYPE_ICON[type];
                  return (
                    <MenuItem key={type} onClick={() => add(type)}>
                      <Icon aria-hidden />
                      {typeLabel(type)}
                    </MenuItem>
                  );
                })}
                {Object.keys(customs).length > 0 && <MenuSeparator />}
                {Object.entries(customs).map(([n, c]) => (
                  <MenuItem key={n} onClick={() => add(`custom:${n}`)}>
                    <Puzzle aria-hidden />
                    {c.label || n}
                  </MenuItem>
                ))}
              </MenuPopup>
            </Menu>
          </div>
        )}
        {writable && dirty && (
          <div className="sticky bottom-0 z-10 flex items-center justify-end gap-2 border-t bg-background py-3 motion-safe:animate-in motion-safe:fade-in">
            <span className="me-auto text-meta text-muted-foreground" aria-live="polite">
              {t("settings.unsaved")}
            </span>
            <Button type="button" variant="ghost" onClick={discard}>
              {t("widgets.discard")}
            </Button>
            <Button type="submit" loading={save.isPending}>
              {t("fb.save_survey")}
            </Button>
          </div>
        )}
      </form>
      {/* beside the editor where there is room for both; "Take test survey" runs it anywhere */}
      {wide && (
        <div className="min-w-0 xl:sticky xl:top-6">
          <SurveyPreview
            questions={rows.map(cleanQuestion)}
            description={description.trim() || null}
            activeId={activeRow?.id}
            look={look}
            projectId={projectId}
            ui={template || kit ? { template, kit } : null}
            onStep={(id) => {
              const r = rows.find((x) => x.id === id);
              if (r && r._k !== active) setActive(r._k);
            }}
          />
        </div>
      )}
    </div>
  );
}

const XL = "(min-width: 80rem)";

/** Whether the preview fits beside the editor (Tailwind's xl); below it the preview is not mounted at all. */
function useWide() {
  const [wide, setWide] = useState(
    () => typeof matchMedia === "function" && matchMedia(XL).matches,
  );
  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const m = matchMedia(XL);
    const on = () => setWide(m.matches);
    m.addEventListener("change", on);
    return () => m.removeEventListener("change", on);
  }, []);
  return wide;
}

type ReorderProps = ReturnType<typeof useReorder>;

function QuestionCard({
  row: q,
  n,
  total,
  open,
  focus,
  onFocused,
  writable,
  later,
  stored,
  defaults,
  customs,
  error,
  item,
  handle,
  onOpen,
  onChange,
  onDuplicate,
  onRemove,
  onMove,
}: {
  row: Row;
  n: number;
  total: number;
  open: boolean;
  focus: boolean;
  onFocused: () => void;
  writable: boolean;
  later: Row[];
  /** the choice values stored on the server for this question (not derived from labels any more) */
  stored?: Set<string>;
  defaults: SentimentOption[];
  customs: Customs;
  error?: string;
  item: ReturnType<ReorderProps["item"]>;
  handle: ReturnType<ReorderProps["handle"]>;
  onOpen: () => void;
  onChange: (p: Partial<Row>) => void;
  onDuplicate: () => void;
  onRemove: () => void;
  onMove: (by: number) => void;
}) {
  const Icon = iconOf(q.type);
  const custom = isCustom(q.type);
  const prompt = useRef<HTMLTextAreaElement>(null);
  useEffect(() => {
    if (focus && open) {
      prompt.current?.focus();
      onFocused();
    }
  }, [focus, open, onFocused]);
  const choice = q.type === "single_choice" || q.type === "multi_choice";
  const scored = scaleOf(q) !== null;
  const overridable = q.type === "rating" || q.type === "csat";
  const questionActions: ActionList = !writable
    ? []
    : [
        {
          id: "duplicate",
          label: t("fb.q_duplicate"),
          icon: <Copy aria-hidden />,
          disabled: total >= 20 && t("fb.q_max"),
          onSelect: () => onDuplicate(),
        },
        {
          id: "up",
          label: t("fb.q_move_up"),
          icon: <ArrowUp aria-hidden />,
          disabled: n === 1,
          onSelect: () => onMove(-1),
        },
        {
          id: "down",
          label: t("fb.q_move_down"),
          icon: <ArrowDown aria-hidden />,
          disabled: n === total,
          onSelect: () => onMove(1),
        },
        {
          id: "remove",
          label: t("fb.q_remove_short"),
          icon: <Trash2 aria-hidden />,
          destructive: true,
          confirm: "undo",
          disabled: total <= 1 && t("fb.q_min"),
          onSelect: () => onRemove(),
        },
      ];
  return (
    <ContextMenu
      actions={questionActions}
      render={<li />}
      {...item}
      aria-label={t("fb.question_n", { n })}
      className={cn(
        "group/q min-w-0 rounded-xl border bg-card data-dragging:opacity-50 data-over:border-t-brand",
        error && "border-destructive/50",
      )}
    >
      <div className="flex min-w-0 items-center gap-1.5 py-1.5 ps-1.5 pe-2">
        {writable && (
          <button
            type="button"
            {...handle}
            aria-label={t("fb.q_reorder_n", { n })}
            className="flex h-8 w-5 shrink-0 cursor-grab items-center justify-center rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
          >
            <GripVertical className="size-4" aria-hidden />
          </button>
        )}
        <span className="w-5 shrink-0 text-center text-meta text-muted-foreground tabular-nums">
          {n}
        </span>
        <Icon className="size-4 shrink-0 text-muted-foreground" aria-hidden />
        {open ? (
          // a prompt is one line of text that wraps (no line breaks): the box grows with it
          <textarea
            ref={prompt}
            rows={1}
            aria-label={t("fb.q_prompt")}
            value={q.prompt}
            maxLength={500}
            placeholder={t("fb.q_prompt_placeholder")}
            aria-invalid={(error && !q.prompt.trim()) || undefined}
            onChange={(e) => onChange({ prompt: e.target.value.replace(/\s*\n\s*/g, " ") })}
            onKeyDown={(e) => {
              if (e.key === "Enter") e.preventDefault();
            }}
            className="field-sizing-content min-h-8 min-w-0 flex-1 resize-none rounded-md bg-transparent px-1.5 py-1.5 font-medium text-body leading-5 outline-none placeholder:text-gray-600 hover:bg-gray-200 focus-visible:bg-background focus-visible:ring-2 focus-visible:ring-ring aria-invalid:ring-2 aria-invalid:ring-destructive/40"
          />
        ) : (
          <button
            type="button"
            aria-expanded={false}
            onClick={onOpen}
            className="flex h-8 min-w-0 flex-1 items-center gap-2 rounded-md px-1.5 text-start outline-none hover:bg-gray-200 focus-visible:ring-2 focus-visible:ring-ring"
          >
            <span className={cn("truncate", !q.prompt && "text-muted-foreground")}>
              {q.prompt || t("fb.untitled_question")}
            </span>
            {q.required && (
              <span className="text-muted-foreground">
                <span aria-hidden>*</span>
                <span className="sr-only">{t("fb.q_required")}</span>
              </span>
            )}
          </button>
        )}
        {(q.logic?.length ?? 0) > 0 && (
          <>
            <Tip label={t("fb.has_logic")}>
              <GitBranch className="size-3.5 shrink-0 text-muted-foreground" aria-hidden />
            </Tip>
            <span className="sr-only">{t("fb.has_logic")}</span>
          </>
        )}
        {error && !open && (
          <CircleAlert className="size-3.5 shrink-0 text-destructive-foreground" aria-hidden />
        )}
        {writable && (
          <ActionMenu size="icon-sm" label={t("fb.q_more_n", { n })} actions={questionActions} />
        )}
      </div>
      {open && (
        <div className="flex min-w-0 flex-col gap-4 border-t px-4 pt-3 pb-4">
          <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
            {custom ? (
              <span className="inline-flex items-center gap-1.5 text-sm">
                <Puzzle className="size-4 text-muted-foreground" aria-hidden />
                {typeLabel(q.type, customs)}
              </span>
            ) : (
              <Choice
                size="sm"
                label={t("fb.question_type_n", { n })}
                value={q.type}
                options={QUESTION_TYPES.map((x) => {
                  const I = TYPE_ICON[x];
                  return { value: x, label: typeLabel(x), icon: <I aria-hidden /> };
                })}
                onChange={(v) => {
                  const type = v as QuestionType;
                  const fresh = newQuestion(type, q.id);
                  onChange({
                    ...fresh,
                    ...q,
                    type,
                    choices: q.choices ?? fresh.choices,
                    scale: q.scale ?? fresh.scale,
                  });
                }}
              />
            )}
            <div className="flex items-center gap-2 text-sm">
              <Switch
                aria-label={t("fb.q_required_n", { n })}
                checked={!!q.required}
                onCheckedChange={(c) => onChange({ required: c })}
              />
              <span aria-hidden>{t("fb.q_required")}</span>
            </div>
          </div>
          {scored && <ScaleOptions q={q} n={n} onChange={onChange} />}
          {choice && <ChoicesEditor q={q} n={n} stored={stored} onChange={onChange} />}
          {custom && (
            <SettingsForm
              n={n}
              schema={customs[q.type.slice(7)]?.settings_schema ?? null}
              value={q.settings ?? {}}
              onChange={(settings) => onChange({ settings })}
            />
          )}
          <OptionalFields>
            {q.type === "open_text" && (
              <OptionalField label={t("fb.q_placeholder")} set={!!q.placeholder}>
                <Field>
                  <FieldLabel>{t("fb.q_placeholder")}</FieldLabel>
                  <Input
                    value={q.placeholder ?? ""}
                    maxLength={100}
                    onChange={(e) => onChange({ placeholder: e.target.value })}
                  />
                </Field>
              </OptionalField>
            )}
            <OptionalField
              label={t("fb.logic")}
              set={(q.logic?.length ?? 0) > 0}
              onOpen={() => {
                if (!q.logic?.length) onChange({ logic: [firstRule(q, later)] });
              }}
            >
              <LogicEditor q={q} n={n} later={later} onChange={(logic) => onChange({ logic })} />
            </OptionalField>
            {overridable && (
              <OptionalField
                label={t("fb.q_override")}
                set={!!q.sentiment_options}
                onOpen={() => onChange({ sentiment_options: defaults.map((o) => ({ ...o })) })}
              >
                <div className="flex flex-col gap-3 rounded-lg border p-3">
                  <div className="flex items-center gap-2 text-sm">
                    <Switch
                      aria-label={t("fb.q_override_n", { n })}
                      checked={!!q.sentiment_options}
                      onCheckedChange={(c) =>
                        onChange({
                          sentiment_options: c ? defaults.map((o) => ({ ...o })) : undefined,
                        })
                      }
                    />
                    <span aria-hidden>{t("fb.q_override")}</span>
                  </div>
                  {q.sentiment_options && (
                    <OptionsEditor
                      label={t("fb.q_options_n", { n })}
                      value={q.sentiment_options}
                      onChange={(sentiment_options) => onChange({ sentiment_options })}
                    />
                  )}
                </div>
              </OptionalField>
            )}
            <IdChip q={q} n={n} invalid={!!error && !VALUE_RE.test(q.id)} onChange={onChange} />
          </OptionalFields>
          {error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {error}
            </p>
          )}
        </div>
      )}
    </ContextMenu>
  );
}

/** The id as a mono chip; a click turns it into an input (and stops deriving it from the prompt). */
function IdChip({
  q,
  n,
  invalid,
  onChange,
}: {
  q: Row;
  n: number;
  invalid: boolean;
  onChange: (p: Partial<Row>) => void;
}) {
  const [editing, setEditing] = useState(false);
  if (editing || invalid)
    return (
      <Input
        autoFocus={editing}
        size="sm"
        aria-label={t("fb.q_id_n", { n })}
        className="h-7 w-56 font-mono"
        value={q.id}
        maxLength={32}
        spellCheck={false}
        aria-invalid={invalid || undefined}
        onChange={(e) => onChange({ id: e.target.value, _auto: false })}
        onBlur={() => setEditing(false)}
      />
    );
  return (
    <Tip label={t("fb.q_id_tip")}>
      <Button
        type="button"
        size="xs"
        variant="outline"
        className="ms-auto rounded-full font-mono text-muted-foreground hover:text-foreground"
        aria-label={t("fb.q_id_edit", { n, id: q.id })}
        onClick={() => setEditing(true)}
      >
        <Hash aria-hidden />
        {q.id}
      </Button>
    </Tip>
  );
}

function ScaleOptions({
  q,
  n,
  onChange,
}: {
  q: Row;
  n: number;
  onChange: (p: Partial<Row>) => void;
}) {
  const scale = scaleOf(q) ?? [];
  return (
    <div className="grid gap-3 sm:grid-cols-2">
      {q.type === "rating" && (
        <div className="flex flex-wrap gap-3 sm:col-span-2">
          <Field>
            <FieldLabel>{t("fb.q_scale_to")}</FieldLabel>
            <Choice
              size="sm"
              label={t("fb.q_scale_n", { n })}
              value={String(q.scale ?? 5)}
              options={[2, 3, 4, 5, 6, 7, 8, 9, 10].map((v) => ({
                value: String(v),
                label: t("fb.scale_1_to", { n: v }),
              }))}
              onChange={(v) => onChange({ scale: Number(v) })}
            />
          </Field>
          <Field>
            <FieldLabel>{t("fb.q_display")}</FieldLabel>
            <Choice
              size="sm"
              label={t("fb.q_display_n", { n })}
              value={q.display ?? "numbers"}
              options={[
                { value: "numbers", label: t("fb.display_numbers") },
                { value: "stars", label: t("fb.display_stars") },
              ]}
              onChange={(v) => onChange({ display: v as "numbers" | "stars" })}
            />
          </Field>
        </div>
      )}
      <Field>
        <FieldLabel>{t("fb.q_low_label_at", { v: scale[0] ?? "" })}</FieldLabel>
        <Input
          value={q.low_label ?? ""}
          maxLength={60}
          placeholder={t("fb.tpl_nps_low")}
          onChange={(e) => onChange({ low_label: e.target.value })}
        />
      </Field>
      <Field>
        <FieldLabel>{t("fb.q_high_label_at", { v: scale[scale.length - 1] ?? "" })}</FieldLabel>
        <Input
          value={q.high_label ?? ""}
          maxLength={60}
          placeholder={t("fb.tpl_nps_high")}
          onChange={(e) => onChange({ high_label: e.target.value })}
        />
      </Field>
    </div>
  );
}

function ChoicesEditor({
  q,
  n,
  stored,
  onChange,
}: {
  q: Row;
  n: number;
  stored?: Set<string>;
  onChange: (p: Partial<Row>) => void;
}) {
  const cs = q.choices ?? [];
  const [editing, setEditing] = useState<Set<number>>(new Set());
  // a renamed value takes its logic rules along (a removed one's rules are dropped by fitLogic)
  const setChoices = (choices: { value: string; label: string }[], from?: string, to?: string) =>
    onChange(
      from !== undefined && from !== to && q.logic?.length
        ? {
            choices,
            logic: q.logic.map((r) =>
              opTakesValue(r.if) && r.value === from ? { ...r, value: to } : r,
            ),
          }
        : { choices },
    );
  const reorder = useReorder(cs, setChoices);
  // a value follows its label while it is a placeholder or still the label's own (and not stored yet)
  const derived = (c: { value: string; label: string }) =>
    !stored?.has(c.value) && (/^option_\d+$/.test(c.value) || c.value === valueFromLabel(c.label));
  const set = (i: number, label: string) => {
    const c = cs[i];
    let value = c.value;
    if (derived(c)) {
      const taken = new Set([...cs.filter((_, j) => j !== i).map((x) => x.value), "other", "none"]);
      const base = valueFromLabel(label) || c.value;
      value = base;
      for (let k = 2; taken.has(value); k++) value = `${base.slice(0, 29)}_${k}`;
    }
    setChoices(
      cs.map((x, j) => (j === i ? { value, label } : x)),
      c.value,
      value,
    );
  };
  return (
    <fieldset className="flex min-w-0 flex-col gap-2" aria-label={t("fb.q_choices_n", { n })}>
      <legend className="mb-1 font-medium text-muted-foreground text-sm">
        {t("fb.q_choices")}
      </legend>
      <ol className="flex flex-col gap-1" data-reorder="">
        {cs.map((c, i) => {
          const m = i + 1;
          return (
            <li
              // biome-ignore lint/suspicious/noArrayIndexKey: positional rows; a label edit must keep focus
              key={i}
              {...reorder.item(i)}
              className="group flex min-w-0 items-center gap-2 rounded-lg border-transparent border-t-2 data-dragging:opacity-50 data-over:border-t-brand"
            >
              <button
                type="button"
                {...reorder.handle(i)}
                aria-label={t("fb.choice_reorder_n", { n: m })}
                className="-ms-1 flex h-8 w-5 shrink-0 cursor-grab items-center justify-center rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
              >
                <GripVertical className="size-4" aria-hidden />
              </button>
              <Input
                aria-label={t("fb.choice_label_n", { n: m })}
                className="min-w-0 flex-1"
                value={c.label}
                maxLength={100}
                placeholder={t("fb.choice_placeholder", { n: m })}
                onChange={(e) => set(i, e.target.value)}
              />
              {editing.has(i) || !VALUE_RE.test(c.value) ? (
                <Input
                  aria-label={t("fb.choice_value_n", { n: m })}
                  size="sm"
                  className="h-7 w-28 shrink-0 font-mono"
                  value={c.value}
                  maxLength={32}
                  spellCheck={false}
                  aria-invalid={!VALUE_RE.test(c.value) || undefined}
                  onChange={(e) =>
                    setChoices(
                      cs.map((x, j) => (j === i ? { ...x, value: e.target.value } : x)),
                      c.value,
                      e.target.value,
                    )
                  }
                />
              ) : (
                <Tip label={t("widgets.value_tip")}>
                  <button
                    type="button"
                    className="w-28 shrink-0 truncate rounded-sm text-start font-mono text-muted-foreground text-xs outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                    aria-label={t("widgets.edit_value", { n: m, value: c.value })}
                    onClick={() => setEditing((s) => new Set(s).add(i))}
                  >
                    {c.value}
                  </button>
                </Tip>
              )}
              <Button
                type="button"
                size="icon-sm"
                variant="ghost"
                aria-label={t("fb.choice_remove_n", { n: m })}
                disabled={cs.length <= 2}
                className="opacity-0 group-focus-within:opacity-100 group-hover:opacity-100 disabled:invisible"
                onClick={() => setChoices(cs.filter((_, j) => j !== i))}
              >
                <X aria-hidden />
              </Button>
            </li>
          );
        })}
      </ol>
      {reorder.status}
      <div className="flex flex-wrap items-center gap-x-5 gap-y-2">
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={cs.length >= 20}
          onClick={() => {
            const used = new Set(cs.map((c) => c.value));
            let k = cs.length + 1;
            while (used.has(`option_${k}`)) k++;
            setChoices([...cs, { value: `option_${k}`, label: "" }]);
          }}
        >
          <Plus aria-hidden />
          {t("fb.add_choice")}
        </Button>
        <div className="flex items-center gap-2 text-sm">
          <Switch
            aria-label={t("fb.q_other_n", { n })}
            checked={!!q.other}
            onCheckedChange={(c) => onChange({ other: c })}
          />
          <span aria-hidden>{t("fb.q_other")}</span>
        </div>
        {q.type === "multi_choice" && (
          <div className="flex items-center gap-2 text-sm">
            <Switch
              aria-label={t("fb.q_none_n", { n })}
              checked={!!q.none}
              onCheckedChange={(c) => onChange({ none: c })}
            />
            <span aria-hidden>{t("fb.q_none")}</span>
          </div>
        )}
      </div>
    </fieldset>
  );
}

/** A first rule that makes sense for the type: low scores, the first choice, or "answered". */
function firstRule(q: Question, later: Question[]): LogicRule {
  const goto = later[0]?.id ?? "end";
  const scale = scaleOf(q);
  if (scale) return { if: "lte", value: scale[Math.floor((scale.length - 1) / 2)], goto };
  const values = choiceValues(q);
  if (values.length) return { if: "is", value: values[0], goto };
  return { if: "answered", goto };
}

function opLabel(q: Question, op: LogicOp): string {
  if (q.type === "multi_choice" && op === "is") return t("fb.op_includes");
  if (q.type === "multi_choice" && op === "is_not") return t("fb.op_excludes");
  return t(`fb.op_${op}` as MessageKey);
}

function LogicEditor({
  q,
  n,
  later,
  onChange,
}: {
  q: Question;
  n: number;
  later: Question[];
  onChange: (logic: LogicRule[] | undefined) => void;
}) {
  const rules = q.logic ?? [];
  const scale = scaleOf(q);
  const values = scale
    ? scale.map((v) => ({ value: String(v), label: String(v) }))
    : choiceValues(q).map((v) => ({
        value: v,
        label:
          q.choices?.find((c) => c.value === v)?.label ||
          (v === "other" ? t("fb.choice_other") : v === "none" ? t("fb.choice_none") : v),
      }));
  const targets = [
    ...later.map((x) => ({
      value: x.id,
      label: `${t("fb.question_n", { n: n + 1 + later.indexOf(x) })}: ${x.prompt || t("fb.untitled_question")}`,
    })),
    { value: "end", label: t("fb.logic_end") },
  ];
  const set = (j: number, p: Partial<LogicRule>) =>
    onChange(rules.map((r, k) => (k === j ? { ...r, ...p } : r)));
  return (
    <fieldset
      className="flex min-w-0 flex-col gap-2 rounded-lg bg-gray-200/60 p-3"
      aria-label={t("fb.logic_of_n", { n })}
    >
      {rules.map((r, j) => {
        const m = j + 1;
        return (
          // biome-ignore lint/suspicious/noArrayIndexKey: positional rules
          <div key={j} className="flex min-w-0 flex-wrap items-center gap-1.5 text-sm">
            <span className="min-w-5 shrink-0 text-muted-foreground">
              {j === 0 ? t("fb.logic_if") : t("fb.logic_else_if")}
            </span>
            <Choice
              size="sm"
              label={t("fb.logic_op_n", { n: m })}
              value={r.if}
              options={logicOps(q.type).map((op) => ({ value: op, label: opLabel(q, op) }))}
              onChange={(v) => {
                const op = v as LogicOp;
                set(j, {
                  if: op,
                  value: opTakesValue(op)
                    ? (r.value ?? (scale ? scale[0] : values[0]?.value))
                    : undefined,
                });
              }}
            />
            {opTakesValue(r.if) && (
              <Choice
                size="sm"
                label={t("fb.logic_value_n", { n: m })}
                value={String(r.value ?? "")}
                options={values}
                onChange={(v) => set(j, { value: scale ? Number(v) : v })}
              />
            )}
            <ArrowRight className="size-3.5 shrink-0 text-muted-foreground" aria-hidden />
            <Choice
              size="sm"
              className="max-w-72 flex-1"
              label={t("fb.logic_goto_n", { n: m })}
              value={r.goto}
              options={targets}
              onChange={(v) => set(j, { goto: v })}
            />
            <Button
              type="button"
              size="icon-sm"
              variant="ghost"
              aria-label={t("fb.logic_remove_n", { n: m })}
              onClick={() => {
                const next = rules.filter((_, k) => k !== j);
                onChange(next.length ? next : undefined);
              }}
            >
              <X aria-hidden />
            </Button>
          </div>
        );
      })}
      <div>
        <Button
          type="button"
          size="xs"
          variant="ghost"
          disabled={rules.length >= 10}
          onClick={() => onChange([...rules, firstRule(q, later)])}
        >
          <Plus aria-hidden />
          {t("fb.logic_add")}
        </Button>
      </div>
    </fieldset>
  );
}

/**
 * The settings of a custom question, a form generated from the kit's settings schema (19 §9.2): strings (a select
 * for an enum), numbers, booleans and string lists; without a schema of plain properties, the settings as JSON.
 */
function SettingsForm({
  n,
  schema,
  value,
  onChange,
}: {
  n: number;
  schema: JsonSchema | null;
  value: Record<string, unknown>;
  onChange: (v: Record<string, unknown>) => void;
}) {
  const props = schema?.properties;
  const [raw, setRaw] = useState(() => JSON.stringify(value, null, 2));
  const [bad, setBad] = useState(false);
  if (!props || Object.keys(props).length === 0)
    return (
      <Field>
        <FieldLabel>{t("fb.q_settings_json")}</FieldLabel>
        <Textarea
          value={raw}
          rows={3}
          className="font-mono"
          aria-invalid={bad || undefined}
          onChange={(e) => {
            setRaw(e.target.value);
            try {
              const v = JSON.parse(e.target.value || "{}");
              const ok = v !== null && typeof v === "object" && !Array.isArray(v);
              setBad(!ok);
              if (ok) onChange(v);
            } catch {
              setBad(true);
            }
          }}
        />
        {bad && (
          <p role="alert" className="text-destructive-foreground text-sm">
            {t("fb.q_settings_invalid")}
          </p>
        )}
      </Field>
    );
  const set = (k: string, v: unknown) => {
    const next = { ...value };
    if (v === undefined || v === "") delete next[k];
    else next[k] = v;
    onChange(next);
  };
  const kindOf = (p: JsonSchema) => (Array.isArray(p.type) ? p.type[0] : p.type);
  return (
    <fieldset className="flex flex-col gap-3" aria-label={t("fb.q_settings_n", { n })}>
      {Object.entries(props).map(([k, p]) => {
        const label = p.title ?? k;
        const kind = kindOf(p);
        const v = value[k];
        if (kind === "boolean")
          return (
            <div key={k} className="flex items-center gap-2 text-sm">
              <Switch aria-label={label} checked={v === true} onCheckedChange={(c) => set(k, c)} />
              <span aria-hidden>{label}</span>
            </div>
          );
        if (p.enum)
          return (
            <Field key={k}>
              <FieldLabel>{label}</FieldLabel>
              <Select
                items={p.enum.map((x) => ({ value: String(x), label: String(x) }))}
                value={v === undefined ? null : String(v)}
                onValueChange={(x) =>
                  set(
                    k,
                    p.enum?.find((e) => String(e) === x),
                  )
                }
              >
                <SelectTrigger aria-label={label}>
                  <SelectValue />
                </SelectTrigger>
                <SelectPopup>
                  {p.enum.map((x) => (
                    <SelectItem key={String(x)} value={String(x)}>
                      {String(x)}
                    </SelectItem>
                  ))}
                </SelectPopup>
              </Select>
            </Field>
          );
        const numeric = kind === "number" || kind === "integer";
        const list = kind === "array";
        return (
          <Field key={k}>
            <FieldLabel>{label}</FieldLabel>
            <Input
              type={numeric ? "number" : "text"}
              min={p.minimum}
              max={p.maximum}
              value={list && Array.isArray(v) ? v.join(", ") : v === undefined ? "" : String(v)}
              onChange={(e) => {
                const x = e.target.value;
                if (numeric) set(k, x === "" ? undefined : Number(x));
                else if (list)
                  set(
                    k,
                    x
                      .split(",")
                      .map((y) => y.trim())
                      .filter(Boolean),
                  );
                else set(k, x);
              }}
            />
          </Field>
        );
      })}
    </fieldset>
  );
}
