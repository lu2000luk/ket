// The Builder tab's config column (15 §7.7, DESIGN.md "Builders"): inline rows of chips (`Source [Events ▾]`,
// `Join`, `Columns`, `Filter`, `Summarize [Count] by [+] per [day ▾]`, `Sort`, `Limit`). A chip opens its editor in
// a popover and edits apply as they are made; a chip added from a `+` menu opens at once and goes again when it is
// closed still empty. Keyboard: every chip and `+` is a Tab stop, `+` opens the add menu of the focused section,
// Backspace or Delete on a chip removes it, ⌘/Ctrl+Enter runs the full query.
import {
  Braces,
  Calendar,
  CircleAlert,
  Fingerprint,
  Hash,
  type LucideIcon,
  Plus,
  Sigma,
  ToggleLeft,
  Type,
  User,
  X,
} from "lucide-react";
import { type KeyboardEvent, type ReactNode, useMemo, useRef, useState } from "react";
import { ChoiceField, Labelled, NumberField, TextField } from "@/components/insights/fields";
import { Panel } from "@/components/page";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { Picker, type PickerOption } from "@/components/ui/picker";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { Textarea } from "@/components/ui/textarea";
import { type MessageKey, t } from "@/lib/i18n";
import {
  appendAt,
  type BuilderState,
  type Column,
  type Cond,
  condReady,
  type Field,
  type FieldKind,
  FORMULA_FNS,
  fieldsOf,
  formulaPath,
  type Group,
  groupItems,
  groupKind,
  HAVING_OPS,
  type Having,
  type Item,
  isFormula,
  isGroup,
  type Join,
  joinAlias,
  kindOf,
  LIMIT_MAX,
  LIST_OPS,
  MAX_DEPTH,
  MEASURES,
  type Measure,
  makeGroup,
  measureNames,
  NO_VALUE,
  NUMERIC_MEASURES,
  OPERATORS,
  outputNames,
  type Relation,
  refLabel,
  type SortKey,
  THIS_UNITS,
  timeField,
  UNITS,
  updateAt,
  viewFields,
} from "@/lib/query-builder";
import type { SqlSchema } from "@/lib/sql";

const KIND_ICON: Record<FieldKind, LucideIcon> = {
  text: Type,
  number: Hash,
  datetime: Calendar,
  boolean: ToggleLeft,
  array: Braces,
  id: Fingerprint,
  user: User,
};

const opLabel = (op: string) => t(`qb.op.${op}` as MessageKey);
const fnLabel = (fn: string) => t(`qb.fn.${fn}` as MessageKey);
const unitLabel = (u: string) => t(`qb.unit.${u}` as MessageKey);
const unitsLabel = (u: string) => t(`qb.units.${u}` as MessageKey);
const viewLabel = (v: string) => v.charAt(0).toUpperCase() + v.slice(1).replace(/_/g, " ");

/** The value shape an operator takes; a switch between operators of one shape keeps the value. */
function valueShape(op: string): string {
  if (NO_VALUE.has(op)) return "none";
  if (LIST_OPS.has(op)) return "list";
  if (op === "in_cohort" || op === "not_in_cohort") return "cohort";
  if (op === "before" || op === "after" || op === "on") return "date";
  if (["in_last", "this", "between"].includes(op)) return op;
  return "scalar";
}

const DEFAULT_OP: Partial<Record<FieldKind, string>> = {
  datetime: "in_last",
  user: "in_cohort",
  boolean: "is_true",
  array: "has",
};
const defaultOp = (k: FieldKind): string => DEFAULT_OP[k] ?? "eq";

const defaultValue = (op: string): unknown =>
  op === "in_last" ? { n: 7, unit: "day" } : op === "this" ? "week" : undefined;

function valueText(c: Cond, cohorts: { id: string; name: string }[]): string {
  const v = c.value;
  if (v == null) return "";
  if (c.op === "in_last") {
    const l = v as { n: number; unit: string };
    return `${l.n} ${unitsLabel(l.unit)}`;
  }
  if (c.op === "this") return unitLabel(String(v));
  if (c.op === "in_cohort" || c.op === "not_in_cohort")
    return cohorts.find((x) => x.id === v)?.name ?? String(v);
  if (Array.isArray(v)) return c.op === "between" ? v.join(" – ") : v.join(", ");
  return String(v);
}

export function condText(
  c: Cond,
  source: string,
  cohorts: { id: string; name: string }[] = [],
): string {
  if (c.op === "dashboard_filters") return opLabel(c.op);
  return [refLabel(c.ref, source) || "…", opLabel(c.op), valueText(c, cohorts)]
    .filter(Boolean)
    .join(" ");
}

function measureText(m: Measure, source: string, cohorts: { id: string; name: string }[]) {
  if (m.as) return m.as;
  if (m.fn === "count") return fnLabel("count");
  if (m.fn === "count_if") {
    const c = m.where && groupItems(m.where)[0];
    return t("qb.count_where", { cond: c && !isGroup(c) ? condText(c, source, cohorts) : "…" });
  }
  return t("qb.fn_of", { fn: fnLabel(m.fn), field: refLabel(m.ref, source) || "…" });
}

const typing = (el: EventTarget) =>
  el instanceof HTMLElement &&
  (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName));

// ---- small parts ----

function FieldPicker({
  fields,
  value,
  onChange,
  label = t("qb.field"),
}: {
  fields: Field[];
  value: string | undefined;
  onChange: (ref: string) => void;
  label?: string;
}) {
  const options: PickerOption[] = fields.map((f) => {
    const Icon = KIND_ICON[f.kind];
    return {
      value: f.ref,
      label: f.label,
      group: f.group,
      hint: t(`qb.kind.${f.kind}` as MessageKey),
      icon: <Icon aria-hidden className="size-4 text-muted-foreground" />,
    };
  });
  // a ref the pickers do not list (read back from SQL) stays selectable
  if (value && !fields.some((f) => f.ref === value))
    options.unshift({ value, label: value, group: t("qb.fields") });
  return (
    <Labelled label={label}>
      <Picker
        label={label}
        size="sm"
        value={value ?? null}
        options={options}
        onChange={(v) => v != null && onChange(v)}
      />
    </Labelled>
  );
}

/** A chip: its label opens the editor; the × (or Backspace/Delete on the chip) removes it. */
function Chip({
  label,
  name,
  onRemove,
  autoOpen,
  incomplete,
  icon,
  children,
}: {
  label: ReactNode;
  /** what the chip is called in "Remove …" */
  name: string;
  onRemove: () => void;
  autoOpen?: boolean;
  /** removed when its editor closes in this state (a chip just added and left empty) */
  incomplete?: boolean;
  icon?: ReactNode;
  children?: ReactNode;
}) {
  const [open, setOpen] = useState(!!autoOpen);
  const removeByKey = (e: KeyboardEvent<HTMLElement>) => {
    if (e.key !== "Backspace" && e.key !== "Delete") return;
    e.preventDefault();
    // the next stop of the same row takes the focus, so the keyboard stays in the section
    const row = e.currentTarget.closest<HTMLElement>("[data-builder-row]");
    onRemove();
    requestAnimationFrame(() =>
      row?.querySelector<HTMLElement>("[data-builder-chip], [data-builder-add]")?.focus(),
    );
  };
  const face = (
    <>
      {icon}
      <span className="truncate">{label}</span>
    </>
  );
  const faceClass =
    "flex h-full min-w-0 items-center gap-1.5 rounded-s-md ps-2 pe-1.5 outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset";
  return (
    <span className="inline-flex h-7 min-w-0 max-w-full items-center rounded-md border bg-background text-body">
      {children ? (
        <Popover
          open={open}
          onOpenChange={(o) => {
            setOpen(o);
            if (!o && incomplete) onRemove();
          }}
        >
          <PopoverTrigger data-builder-chip className={faceClass} onKeyDown={removeByKey}>
            {face}
          </PopoverTrigger>
          <PopoverPopup align="start" className="w-80">
            <div className="flex flex-col gap-3">{children}</div>
          </PopoverPopup>
        </Popover>
      ) : (
        // a chip without an editor (a plain join) still takes focus and Backspace
        <button type="button" data-builder-chip className={faceClass} onKeyDown={removeByKey}>
          {face}
        </button>
      )}
      <Button
        variant="ghost"
        size="icon-xs"
        className="me-0.5"
        aria-label={t("qb.remove", { name })}
        onClick={onRemove}
      >
        <X aria-hidden />
      </Button>
    </span>
  );
}

interface MenuState {
  menu: string | null;
  setMenu: (id: string | null) => void;
}

/** A section's `+`: its add menu, also opened by the `+` key anywhere in the section. */
function AddMenu({
  id,
  section,
  ms,
  children,
}: {
  id: string;
  section: string;
  ms: MenuState;
  children: ReactNode;
}) {
  return (
    <Menu open={ms.menu === id} onOpenChange={(o) => ms.setMenu(o ? id : null)}>
      <MenuTrigger
        render={
          <Button
            variant="ghost"
            size="icon-sm"
            data-builder-add
            shortcut="builder:add"
            aria-label={t("qb.add", { section })}
          />
        }
      >
        <Plus aria-hidden />
      </MenuTrigger>
      <MenuPopup align="start">{children}</MenuPopup>
    </Menu>
  );
}

/** One config row: its label, then its chips. `+` anywhere in it opens `menuId`. */
function Row({
  label,
  menuId,
  ms,
  children,
}: {
  label: string;
  menuId?: string;
  ms: MenuState;
  children: ReactNode;
}) {
  return (
    <fieldset
      aria-label={label}
      data-builder-row
      className="flex min-h-11 min-w-0 items-start gap-3 px-3 py-2"
      onKeyDown={(e) => {
        if (!menuId || e.key !== "+" || typing(e.target)) return;
        e.preventDefault();
        e.stopPropagation();
        ms.setMenu(menuId);
      }}
    >
      <span
        aria-hidden
        className="w-[4.5rem] shrink-0 pt-1.5 font-medium text-meta text-muted-foreground"
      >
        {label}
      </span>
      <div className="flex min-w-0 flex-1 flex-wrap items-center gap-1.5">{children}</div>
    </fieldset>
  );
}

// ---- editors ----

function ValueEditor({
  cond,
  kind,
  cohorts,
  onChange,
}: {
  cond: Cond;
  kind: FieldKind;
  cohorts: { id: string; name: string }[];
  onChange: (value: unknown) => void;
}) {
  const shape = valueShape(cond.op);
  const num = kind === "number";
  const asValue = (s: string): string | number => {
    const v = s.trim();
    return num && v !== "" && !Number.isNaN(Number(v)) ? Number(v) : s;
  };
  const dateType = kind === "datetime" ? "date" : "text";
  switch (shape) {
    case "none":
      return null;
    case "list":
      return (
        <TextField
          label={t("qb.value")}
          placeholder={t("qb.values_hint")}
          value={Array.isArray(cond.value) ? cond.value.join(", ") : ""}
          onChange={(s) =>
            onChange(
              s
                .split(",")
                .map((x) => x.trim())
                .filter(Boolean)
                .map(asValue),
            )
          }
        />
      );
    case "in_last": {
      const v = (cond.value as { n?: number; unit?: string }) ?? {};
      return (
        <div className="grid grid-cols-2 gap-2">
          <NumberField
            label={t("qb.n")}
            min={1}
            value={v.n}
            onChange={(n) => onChange({ ...v, n })}
          />
          <ChoiceField
            label={t("qb.unit")}
            value={v.unit ?? "day"}
            options={UNITS.map((u) => ({ value: u, label: unitsLabel(u) }))}
            onChange={(unit) => onChange({ ...v, unit })}
          />
        </div>
      );
    }
    case "this":
      return (
        <ChoiceField
          label={t("qb.unit")}
          value={String(cond.value ?? "week")}
          options={THIS_UNITS.map((u) => ({ value: u, label: unitLabel(u) }))}
          onChange={onChange}
        />
      );
    case "date":
      return (
        <TextField
          label={t("qb.value")}
          type="date"
          value={String(cond.value ?? "")}
          onChange={onChange}
        />
      );
    case "between": {
      const [a, b] = Array.isArray(cond.value) ? cond.value : ["", ""];
      const parse = (s: string) => (num ? asValue(s) : s);
      return (
        <div className="grid grid-cols-2 gap-2">
          <TextField
            label={t("qb.from")}
            type={dateType}
            value={a == null ? "" : String(a)}
            onChange={(s) => onChange([parse(s), b])}
          />
          <TextField
            label={t("qb.to")}
            type={dateType}
            value={b == null ? "" : String(b)}
            onChange={(s) => onChange([a, parse(s)])}
          />
        </div>
      );
    }
    case "cohort":
      return cohorts.length ? (
        <Labelled label={t("qb.cohort")}>
          <Picker
            label={t("qb.cohort")}
            size="sm"
            value={cond.value == null ? null : String(cond.value)}
            options={cohorts.map((c) => ({ value: c.id, label: c.name }))}
            onChange={(v) => v != null && onChange(v)}
          />
        </Labelled>
      ) : (
        <TextField
          label={t("qb.cohort")}
          placeholder="coh_…"
          value={String(cond.value ?? "")}
          onChange={onChange}
        />
      );
    default:
      return (
        <TextField
          label={t("qb.value")}
          value={cond.value == null ? "" : String(cond.value)}
          onChange={(s) => onChange(s === "" ? undefined : asValue(s))}
        />
      );
  }
}

function CondEditor({
  cond,
  fields,
  cohorts,
  onChange,
}: {
  cond: Cond;
  fields: Field[];
  cohorts: { id: string; name: string }[];
  onChange: (c: Cond) => void;
}) {
  if (cond.op === "dashboard_filters") return null;
  const kind = kindOf(cond.ref, fields);
  const ops = OPERATORS[kind].includes(cond.op) ? OPERATORS[kind] : [cond.op, ...OPERATORS[kind]];
  const setOp = (op: string) =>
    onChange({
      ...cond,
      op,
      value: valueShape(op) === valueShape(cond.op) ? cond.value : defaultValue(op),
    });
  return (
    <>
      <FieldPicker
        fields={fields}
        value={cond.ref}
        onChange={(ref) => {
          const k = kindOf(ref, fields);
          const op = OPERATORS[k].includes(cond.op) ? cond.op : defaultOp(k);
          const { type: _type, ...rest } = cond;
          onChange({
            ...rest,
            ref,
            op,
            value: op === cond.op && k === kind ? cond.value : defaultValue(op),
          });
        }}
      />
      <ChoiceField
        label={t("qb.operator")}
        value={cond.op}
        options={ops.map((o) => ({ value: o, label: opLabel(o) }))}
        onChange={setOp}
      />
      <ValueEditor
        cond={cond}
        kind={kind}
        cohorts={cohorts}
        onChange={(value) => onChange({ ...cond, value })}
      />
    </>
  );
}

function MeasureEditor({
  m,
  fields,
  cohorts,
  placeholder,
  onChange,
  allowCountIf = true,
}: {
  m: Measure;
  fields: Field[];
  cohorts: { id: string; name: string }[];
  placeholder: string;
  onChange: (m: Measure) => void;
  allowCountIf?: boolean;
}) {
  const fns = MEASURES.filter((f) => allowCountIf || f !== "count_if");
  const offered = NUMERIC_MEASURES.has(m.fn) ? fields.filter((f) => f.kind === "number") : fields;
  const where = m.where && groupItems(m.where)[0];
  const cond: Cond = where && !isGroup(where) ? where : { op: "eq" };
  return (
    <>
      <ChoiceField
        label={t("qb.measure_fn")}
        value={m.fn}
        options={fns.map((f) => ({ value: f, label: fnLabel(f) }))}
        onChange={(fn) => {
          const next: Measure = { fn, ...(m.as ? { as: m.as } : {}) };
          if (fn === "count_if") next.where = m.where ?? { all: [{ op: "eq" }] };
          else if (fn !== "count") next.ref = m.ref;
          onChange(next);
        }}
      />
      {m.fn !== "count" && m.fn !== "count_if" && (
        <FieldPicker fields={offered} value={m.ref} onChange={(ref) => onChange({ ...m, ref })} />
      )}
      {m.fn === "count_if" && (
        <fieldset className="flex flex-col gap-3 rounded-md bg-muted p-2">
          <legend className="sr-only">{t("qb.where")}</legend>
          <CondEditor
            cond={cond}
            fields={fields}
            cohorts={cohorts}
            onChange={(c) => onChange({ ...m, where: { all: [c] } })}
          />
        </fieldset>
      )}
      <TextField
        label={t("qb.name_optional")}
        value={m.as ?? ""}
        placeholder={placeholder}
        onChange={(as) => {
          const { as: _as, ...rest } = m;
          onChange(as.trim() ? { ...rest, as } : rest);
        }}
      />
    </>
  );
}

function FormulaEditor({
  col,
  fields,
  source,
  error,
  onChange,
}: {
  col: Extract<Column, { formula: string }>;
  fields: Field[];
  source: string;
  error?: string;
  onChange: (c: Extract<Column, { formula: string }>) => void;
}) {
  const area = useRef<HTMLTextAreaElement>(null);
  const insert = (text: string, caretBack = 0) => {
    const el = area.current;
    const at = el?.selectionStart ?? col.formula.length;
    const end = el?.selectionEnd ?? at;
    const next = col.formula.slice(0, at) + text + col.formula.slice(end);
    onChange({ ...col, formula: next });
    requestAnimationFrame(() => {
      el?.focus();
      const p = at + text.length - caretBack;
      el?.setSelectionRange(p, p);
    });
  };
  return (
    <>
      <Labelled label={t("qb.formula")}>
        <Textarea
          ref={area}
          rows={3}
          className="font-mono"
          aria-label={t("qb.formula")}
          aria-invalid={error ? true : undefined}
          placeholder={t("qb.formula_placeholder")}
          value={col.formula}
          onChange={(e) => onChange({ ...col, formula: e.target.value })}
        />
      </Labelled>
      {error && (
        <p role="alert" className="text-destructive-foreground text-meta">
          {error}
        </p>
      )}
      <fieldset aria-label={t("qb.formula_functions")} className="flex min-w-0 flex-wrap gap-1">
        {FORMULA_FNS.map((fn) => (
          <Button
            key={fn}
            variant="outline"
            size="xs"
            className="font-mono"
            onClick={() => insert(`${fn}()`, 1)}
          >
            {fn}
          </Button>
        ))}
      </fieldset>
      <Labelled label={t("qb.formula_insert_field")}>
        <Picker
          label={t("qb.formula_insert_field")}
          size="sm"
          value={null}
          options={fields
            .filter((f) => f.kind !== "user")
            .map((f) => ({ value: f.ref, label: f.label, group: f.group }))}
          onChange={(ref) => ref && insert(formulaPath(ref, source))}
        />
      </Labelled>
      <TextField label={t("qb.name")} value={col.as} onChange={(as) => onChange({ ...col, as })} />
    </>
  );
}

// ---- filter groups ----

interface FilterCtx {
  source: string;
  fields: Field[];
  cohorts: { id: string; name: string }[];
  fresh: string | null;
  add: (path: number[], item: Cond | Group, fresh: number[]) => void;
  update: (path: number[], f: (x: Cond | Group) => Cond | Group | null) => void;
  ms: MenuState;
}

function FilterGroupView({
  group,
  path,
  depth,
  ctx,
}: {
  group: Group;
  path: number[];
  depth: number;
  ctx: FilterCtx;
}) {
  const items = groupItems(group);
  const kind = groupKind(group);
  const menuId = `filter:${path.join(".")}`;
  const body = (
    <>
      {items.length > 1 && (
        <ChoiceField
          label={t("qb.match")}
          hideLabel
          className="w-24"
          value={kind}
          options={[
            { value: "all", label: t("qb.match_all") },
            { value: "any", label: t("qb.match_any") },
          ]}
          onChange={(k) => ctx.update(path, (g) => (isGroup(g) ? makeGroup(k, groupItems(g)) : g))}
        />
      )}
      {items.map((x, i) => {
        const p = [...path, i];
        const key = `filter:${p.join(".")}`;
        if (isGroup(x))
          return <FilterGroupView key={key} group={x} path={p} depth={depth + 1} ctx={ctx} />;
        const text = condText(x, ctx.source, ctx.cohorts);
        return (
          <Chip
            key={key}
            label={text}
            name={text}
            autoOpen={ctx.fresh === key}
            incomplete={!condReady(x)}
            onRemove={() => ctx.update(p, () => null)}
          >
            <CondEditor
              cond={x}
              fields={ctx.fields}
              cohorts={ctx.cohorts}
              onChange={(c) => ctx.update(p, () => c)}
            />
          </Chip>
        );
      })}
      <AddMenu id={menuId} section={t("qb.filter")} ms={ctx.ms}>
        <MenuItem onClick={() => ctx.add(path, { op: "eq" }, [...path, items.length])}>
          {t("qb.add_condition")}
        </MenuItem>
        {depth < MAX_DEPTH && (
          <MenuItem
            onClick={() => ctx.add(path, { any: [{ op: "eq" }] }, [...path, items.length, 0])}
          >
            {t("qb.add_group")}
          </MenuItem>
        )}
      </AddMenu>
    </>
  );
  if (depth === 1) return body;
  return (
    <fieldset
      aria-label={t("qb.group_label", {
        kind: kind === "any" ? t("qb.match_any") : t("qb.match_all"),
      })}
      data-builder-row
      className="flex min-w-0 basis-full flex-wrap items-center gap-1.5 rounded-md bg-muted p-1.5"
      onKeyDown={(e) => {
        if (e.key !== "+" || typing(e.target)) return;
        e.preventDefault();
        e.stopPropagation();
        ctx.ms.setMenu(menuId);
      }}
    >
      {body}
    </fieldset>
  );
}

// ---- the config column ----

export function BuilderConfig({
  state,
  onChange,
  schema,
  relations,
  error,
  onRun,
  menu,
  onMenu,
}: {
  state: BuilderState;
  onChange: (s: BuilderState) => void;
  schema: SqlSchema | undefined;
  relations: Relation[];
  /** the last `sql.build` error (it names the state path) */
  error?: string | null;
  onRun: () => void;
  /** the open add menu, when the page opens one (the command palette's "add a filter") */
  menu?: string | null;
  onMenu?: (id: string | null) => void;
}) {
  const [ownMenu, setOwnMenu] = useState<string | null>(null);
  const [fresh, setFresh] = useState<string | null>(null);
  const ms: MenuState = {
    menu: menu === undefined ? ownMenu : menu,
    setMenu: onMenu ?? setOwnMenu,
  };
  const { source } = state;
  const fields = useMemo(
    () =>
      fieldsOf(state, schema, relations, {
        properties: t("qb.properties"),
        userProperties: t("qb.user_properties"),
        user: t("qb.user"),
      }),
    [state, schema, relations],
  );
  const valueFields = fields.filter((f) => f.kind !== "user");
  const cohorts = schema?.cohorts ?? [];
  const set = (patch: Partial<BuilderState>) => onChange({ ...state, ...patch });
  const sum = state.summarize;
  const summarized = !!sum;
  const timeFields = valueFields.filter(
    (f) => f.kind === "datetime" && !f.ref.includes(".properties."),
  );
  const outputs = outputNames(sum);
  const measureOut = outputs.filter((o) => o.measure).map((o) => o.name);
  const views = schema?.views.map((v) => v.name) ?? [source];

  const setSum = (patch: Partial<NonNullable<BuilderState["summarize"]>>) => {
    const next = { ...(sum ?? {}), ...patch };
    const empty = !next.measures?.length && !next.group_by?.length && !next.bucket;
    set({ summarize: empty ? undefined : next });
  };

  const filters = state.filters ?? { all: [] };
  const prune = (g: Group, top: boolean): Group | null => {
    const items = groupItems(g).flatMap((x): Item[] => {
      if (!isGroup(x)) return [x];
      const p = prune(x, false);
      return p ? [p] : [];
    });
    return items.length || top ? makeGroup(groupKind(g), items) : null;
  };
  const setFilters = (g: Group) => {
    const p = prune(g, true);
    set({ filters: p && groupItems(p).length ? p : undefined });
  };
  const fctx: FilterCtx = {
    source,
    fields,
    cohorts,
    fresh,
    ms,
    add: (path, item, freshPath) => {
      setFilters(appendAt(filters, path, item));
      setFresh(`filter:${freshPath.join(".")}`);
    },
    update: (path, f) => setFilters(updateAt(filters, path, f)),
  };

  const joins = state.joins ?? [];
  const offered = relations.filter(
    (r) => r.name !== "group" && !joins.some((j) => j.relation === r.id),
  );
  const columns = state.columns ?? [];
  const measures = sum?.measures ?? [];
  const groupBy = sum?.group_by ?? [];
  const having = sum?.having ?? [];
  const sort = state.sort ?? [];
  const sortOptions = summarized
    ? outputs.map((o) => ({ value: o.name, label: o.name }))
    : valueFields.map((f) => ({ value: f.ref, label: f.label }));
  // shortcut: the add menu lists the first 30 keys; a longer list is a picker in the sort chip's editor
  const sortable = sortOptions.filter((o) => !sort.some((k) => k.ref === o.value)).slice(0, 30);
  const formulaError = error && /^columns\.\d+\.formula/.test(error) ? error : undefined;

  const addMeasure = (fn: string) => {
    const m: Measure =
      fn === "count" ? { fn } : fn === "count_if" ? { fn, where: { all: [{ op: "eq" }] } } : { fn };
    setSum({ measures: [...measures, m] });
    setFresh(`measure:${measures.length}`);
  };

  const columnChip = (c: Column, i: number) => {
    const remove = () => set({ columns: columns.filter((_, j) => j !== i) });
    const put = (n: Column) => set({ columns: columns.map((x, j) => (j === i ? n : x)) });
    if (isFormula(c))
      return (
        <Chip
          key={`column:${i}`}
          label={c.as || "ƒ"}
          name={c.as || t("qb.formula")}
          icon={<Sigma aria-hidden className="size-3.5 text-muted-foreground" />}
          autoOpen={fresh === `column:${i}`}
          incomplete={!c.formula.trim() || !c.as}
          onRemove={remove}
        >
          <FormulaEditor
            col={c}
            fields={valueFields}
            source={source}
            error={formulaError}
            onChange={put}
          />
        </Chip>
      );
    const text = c.as || refLabel(c.ref, source) || "…";
    return (
      <Chip
        key={`column:${i}`}
        label={text}
        name={text}
        autoOpen={fresh === `column:${i}`}
        incomplete={!c.ref}
        onRemove={remove}
      >
        <FieldPicker
          fields={valueFields}
          value={c.ref || undefined}
          onChange={(ref) => put({ ...c, ref })}
        />
        <TextField
          label={t("qb.name_optional")}
          value={c.as ?? ""}
          placeholder={refLabel(c.ref, source)}
          onChange={(as) => put(as.trim() ? { ...c, as } : { ref: c.ref })}
        />
      </Chip>
    );
  };

  const joinChip = (j: Join, i: number) => {
    const rel = relations.find((r) => r.id === j.relation);
    const label = rel?.label ?? j.relation;
    const remove = () => set({ joins: joins.filter((_, k) => k !== i) });
    if (!rel || rel.kind === "sugar")
      return <Chip key={`join:${i}`} label={label} name={label} onRemove={remove} />;
    const m = j.measures?.[0] ?? { fn: "count" };
    const put = (n: Join) => set({ joins: joins.map((x, k) => (k === i ? n : x)) });
    return (
      <Chip
        key={`join:${i}`}
        label={`${label}: ${measureNames([m])[0]}`}
        name={label}
        autoOpen={fresh === `join:${i}`}
        onRemove={remove}
      >
        <MeasureEditor
          m={m}
          fields={viewFields(rel.to, schema)}
          cohorts={cohorts}
          allowCountIf={false}
          placeholder={measureNames([{ ...m, as: undefined }])[0]}
          onChange={(nm) => put({ ...j, measures: [nm, ...(j.measures ?? []).slice(1)] })}
        />
        <div className="grid grid-cols-2 gap-2">
          <NumberField
            label={t("qb.within")}
            min={1}
            placeholder="∞"
            value={j.within?.n}
            onChange={(n) => {
              const { within: _w, ...rest } = j;
              put(n ? { ...rest, within: { n, unit: j.within?.unit ?? "day" } } : rest);
            }}
          />
          <ChoiceField
            label={t("qb.unit")}
            value={j.within?.unit ?? "day"}
            options={UNITS.map((u) => ({ value: u, label: unitsLabel(u) }))}
            onChange={(unit) => j.within && put({ ...j, within: { ...j.within, unit } })}
          />
        </div>
        <TextField
          label={t("qb.name_optional")}
          value={j.as ?? ""}
          placeholder={joinAlias({ ...j, as: undefined }, rel)}
          onChange={(as) => {
            const { as: _as, ...rest } = j;
            put(as.trim() ? { ...rest, as } : rest);
          }}
        />
      </Chip>
    );
  };

  const havingChip = (h: Having, i: number) => {
    const put = (n: Having) => setSum({ having: having.map((x, k) => (k === i ? n : x)) });
    const v = Array.isArray(h.value) ? h.value.join(" – ") : (h.value ?? "…");
    const text = `${h.ref} ${opLabel(h.op)} ${v}`;
    const num = (s: string) => (s.trim() === "" || Number.isNaN(Number(s)) ? undefined : Number(s));
    const [a, b] = Array.isArray(h.value) ? h.value : [undefined, undefined];
    return (
      <Chip
        key={`having:${i}`}
        label={text}
        name={text}
        autoOpen={fresh === `having:${i}`}
        incomplete={h.value === undefined}
        onRemove={() => setSum({ having: having.filter((_, k) => k !== i) })}
      >
        <ChoiceField
          label={t("qb.measure")}
          value={h.ref}
          options={measureOut.map((n) => ({ value: n, label: n }))}
          onChange={(ref) => put({ ...h, ref })}
        />
        <ChoiceField
          label={t("qb.operator")}
          value={h.op}
          options={HAVING_OPS.map((o) => ({ value: o, label: opLabel(o) }))}
          onChange={(op) =>
            put({
              ...h,
              op,
              value: op === "between" ? undefined : Array.isArray(h.value) ? undefined : h.value,
            })
          }
        />
        {h.op === "between" ? (
          <div className="grid grid-cols-2 gap-2">
            <NumberField
              label={t("qb.from")}
              value={a}
              onChange={(n) => put({ ...h, value: [n ?? Number.NaN, b ?? Number.NaN] })}
            />
            <NumberField
              label={t("qb.to")}
              value={b}
              onChange={(n) => put({ ...h, value: [a ?? Number.NaN, n ?? Number.NaN] })}
            />
          </div>
        ) : (
          <TextField
            label={t("qb.value")}
            value={h.value === undefined ? "" : String(h.value)}
            onChange={(s) => put({ ...h, value: num(s) })}
          />
        )}
      </Chip>
    );
  };

  const sortChip = (k: SortKey, i: number) => {
    const put = (n: SortKey) => set({ sort: sort.map((x, j) => (j === i ? n : x)) });
    const text = `${summarized ? k.ref : refLabel(k.ref, source) || "…"} ${k.dir === "desc" ? "↓" : "↑"}`;
    return (
      <Chip
        key={`sort:${i}`}
        label={text}
        name={text}
        autoOpen={fresh === `sort:${i}`}
        incomplete={!k.ref}
        onRemove={() => set({ sort: sort.filter((_, j) => j !== i) })}
      >
        {summarized ? (
          <ChoiceField
            label={t("qb.field")}
            value={k.ref || undefined}
            options={sortOptions}
            onChange={(ref) => put({ ...k, ref })}
          />
        ) : (
          <FieldPicker
            fields={valueFields}
            value={k.ref || undefined}
            onChange={(ref) => put({ ...k, ref })}
          />
        )}
        <ChoiceField
          label={t("qb.direction")}
          value={k.dir}
          options={[
            { value: "asc", label: t("qb.asc") },
            { value: "desc", label: t("qb.desc") },
          ]}
          onChange={(dir) => put({ ...k, dir })}
        />
      </Chip>
    );
  };

  return (
    // biome-ignore lint/a11y/noStaticElementInteractions: ⌘/Ctrl+Enter runs from anywhere in the builder
    <div
      className="flex min-w-0 flex-col gap-3"
      onKeyDown={(e) => {
        if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
          e.preventDefault();
          onRun();
        }
      }}
    >
      <Panel role="group" aria-label={t("qb.config")} className="flex flex-col divide-y">
        <Row label={t("qb.source")} ms={ms}>
          <div className="w-48">
            <Picker
              label={t("qb.source")}
              size="sm"
              value={source}
              options={views.map((v) => ({ value: v, label: viewLabel(v), hint: v }))}
              onChange={(v) => v && v !== source && onChange({ source: v, limit: state.limit })}
            />
          </div>
        </Row>

        {(joins.length > 0 || offered.length > 0) && (
          <Row label={t("qb.join")} menuId="join" ms={ms}>
            {joins.map(joinChip)}
            {offered.length > 0 && (
              <AddMenu id="join" section={t("qb.join")} ms={ms}>
                {offered.map((r) => (
                  <MenuItem
                    key={r.id}
                    onClick={() => {
                      set({ joins: [...joins, { relation: r.id }] });
                      if (r.kind === "aggregated") setFresh(`join:${joins.length}`);
                    }}
                  >
                    {r.label}
                  </MenuItem>
                ))}
              </AddMenu>
            )}
          </Row>
        )}

        {!summarized && (
          <Row label={t("qb.columns")} menuId="columns" ms={ms}>
            {columns.length === 0 && (
              <span className="px-1 text-body text-muted-foreground">{t("qb.all_columns")}</span>
            )}
            {columns.map(columnChip)}
            <AddMenu id="columns" section={t("qb.columns")} ms={ms}>
              <MenuItem
                onClick={() => {
                  set({ columns: [...columns, { ref: "" }] });
                  setFresh(`column:${columns.length}`);
                }}
              >
                {t("qb.add_column")}
              </MenuItem>
              <MenuItem
                onClick={() => {
                  set({ columns: [...columns, { formula: "", as: "" }] });
                  setFresh(`column:${columns.length}`);
                }}
              >
                {t("qb.add_formula")}
              </MenuItem>
            </AddMenu>
          </Row>
        )}

        <Row label={t("qb.filter")} menuId="filter:" ms={ms}>
          <FilterGroupView group={filters} path={[]} depth={1} ctx={fctx} />
        </Row>

        <Row label={t("qb.summarize")} menuId="measures" ms={ms}>
          {measures.map((m, i) => {
            const text = measureText(m, source, cohorts);
            return (
              <Chip
                // biome-ignore lint/suspicious/noArrayIndexKey: measures have no ids; their position is their identity
                key={`measure:${i}`}
                label={text}
                name={text}
                autoOpen={fresh === `measure:${i}`}
                incomplete={
                  m.fn === "count_if"
                    ? !(m.where && groupItems(m.where).some((c) => !isGroup(c) && condReady(c)))
                    : m.fn !== "count" && !m.ref
                }
                onRemove={() => setSum({ measures: measures.filter((_, j) => j !== i) })}
              >
                <MeasureEditor
                  m={m}
                  fields={fields}
                  cohorts={cohorts}
                  placeholder={
                    measureNames(measures.map((x, j) => (j === i ? { ...x, as: undefined } : x)))[i]
                  }
                  onChange={(nm) =>
                    setSum({ measures: measures.map((x, j) => (j === i ? nm : x)) })
                  }
                />
              </Chip>
            );
          })}
          <AddMenu id="measures" section={t("qb.summarize")} ms={ms}>
            {MEASURES.map((fn) => (
              <MenuItem key={fn} onClick={() => addMeasure(fn)}>
                {fnLabel(fn)}
              </MenuItem>
            ))}
            {measureOut.length > 0 && (
              <>
                <MenuSeparator />
                <MenuItem
                  onClick={() => {
                    setSum({ having: [...having, { ref: measureOut[0], op: "gt" }] });
                    setFresh(`having:${having.length}`);
                  }}
                >
                  {t("qb.add_having")}
                </MenuItem>
              </>
            )}
          </AddMenu>
          {summarized && (
            <>
              <span className="px-1 text-body text-muted-foreground">{t("qb.by")}</span>
              {groupBy.map((g, i) => {
                const text = g.as || refLabel(g.ref, source) || "…";
                const put = (n: typeof g) =>
                  setSum({ group_by: groupBy.map((x, j) => (j === i ? n : x)) });
                return (
                  <Chip
                    // biome-ignore lint/suspicious/noArrayIndexKey: group keys have no ids; their position is their identity
                    key={`group:${i}`}
                    label={text}
                    name={text}
                    autoOpen={fresh === `group:${i}`}
                    incomplete={!g.ref}
                    onRemove={() => setSum({ group_by: groupBy.filter((_, j) => j !== i) })}
                  >
                    <FieldPicker
                      fields={valueFields}
                      value={g.ref || undefined}
                      onChange={(ref) => put({ ...g, ref })}
                    />
                    <TextField
                      label={t("qb.name_optional")}
                      value={g.as ?? ""}
                      placeholder={refLabel(g.ref, source)}
                      onChange={(as) => put(as.trim() ? { ...g, as } : { ref: g.ref })}
                    />
                  </Chip>
                );
              })}
              <Button
                variant="ghost"
                size="icon-sm"
                data-builder-add
                aria-label={t("qb.add", { section: t("qb.by") })}
                onClick={() => {
                  setSum({ group_by: [...groupBy, { ref: "" }] });
                  setFresh(`group:${groupBy.length}`);
                }}
              >
                <Plus aria-hidden />
              </Button>
              {timeFields.length > 0 && (
                <>
                  <span className="px-1 text-body text-muted-foreground">{t("qb.per")}</span>
                  <ChoiceField
                    label={t("qb.per")}
                    hideLabel
                    className="w-32"
                    value={sum?.bucket?.unit ?? "none"}
                    options={[
                      { value: "none", label: t("qb.per_none") },
                      ...UNITS.map((u) => ({ value: u, label: unitLabel(u) })),
                    ]}
                    onChange={(unit) =>
                      setSum({
                        bucket:
                          unit === "none"
                            ? undefined
                            : {
                                ...(sum?.bucket ?? {}),
                                ref:
                                  sum?.bucket?.ref ??
                                  timeField(source, schema) ??
                                  timeFields[0].ref,
                                unit,
                              },
                      })
                    }
                  />
                  {sum?.bucket && timeFields.length > 1 && (
                    <ChoiceField
                      label={t("qb.time_field")}
                      hideLabel
                      className="w-40"
                      value={sum.bucket.ref}
                      options={timeFields.map((f) => ({ value: f.ref, label: f.label }))}
                      onChange={(ref) => sum.bucket && setSum({ bucket: { ...sum.bucket, ref } })}
                    />
                  )}
                </>
              )}
              {having.length > 0 && (
                <div className="flex basis-full flex-wrap items-center gap-1.5">
                  <span className="px-1 text-body text-muted-foreground">{t("qb.having")}</span>
                  {having.map(havingChip)}
                </div>
              )}
            </>
          )}
        </Row>

        <Row label={t("qb.sort")} menuId="sort" ms={ms}>
          {sort.map(sortChip)}
          {sortable.length > 0 && (
            <AddMenu id="sort" section={t("qb.sort")} ms={ms}>
              {sortable.map((o) => (
                <MenuItem
                  key={o.value}
                  onClick={() =>
                    set({ sort: [...sort, { ref: o.value, dir: summarized ? "desc" : "asc" }] })
                  }
                >
                  {o.label}
                </MenuItem>
              ))}
            </AddMenu>
          )}
        </Row>

        <Row label={t("qb.limit")} ms={ms}>
          <Input
            size="sm"
            type="number"
            min={1}
            max={LIMIT_MAX}
            aria-label={t("qb.limit")}
            className="w-28"
            value={state.limit ?? ""}
            onChange={(e) => {
              const n = Number(e.target.value);
              const { limit: _l, ...rest } = state;
              onChange(
                e.target.value === "" || !n ? rest : { ...rest, limit: Math.min(n, LIMIT_MAX) },
              );
            }}
          />
        </Row>
      </Panel>
      {error && !formulaError && (
        <Alert variant="error">
          <CircleAlert aria-hidden />
          <AlertTitle>{t("qb.build_failed")}</AlertTitle>
          <AlertDescription>
            <p className="font-mono text-mono">{error}</p>
          </AlertDescription>
        </Alert>
      )}
    </div>
  );
}
