// The R-19 grant editor (08 §2.5 api-keys row), after GitHub fine-grained PATs and Cloudflare token permissions:
// each row is [permission or role] · [where: everywhere, projects or environments] · [only names], collapsing to a
// one-line summary; presets fill the rows and a live summary says what the key can do. Shared by key create and edit.
import { Check, Plus, Trash2, X } from "lucide-react";
import { type KeyboardEvent, useState } from "react";
import { Button } from "@/components/ui/button";
import { Picker, type PickerOption } from "@/components/ui/picker";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { PERMISSIONS } from "@/lib/api";
import { type MessageKey, roleLabel, t } from "@/lib/i18n";
import { emptyRow, type GrantRow, MATCHERS, type Matcher, ROLES, rowProblem } from "@/lib/keys";
import type { MeOrg } from "@/lib/session";
import { cn } from "@/lib/utils";

const ACTIONS: Record<string, MessageKey> = {
  read: "keys.verb.read",
  write: "keys.verb.write",
  delete: "keys.verb.delete",
  admin: "keys.verb.admin",
  "*": "keys.verb.admin",
  deploy: "keys.verb.deploy",
};
const verb = (action: string) =>
  ACTIONS[action] ? t(ACTIONS[action]) : action.charAt(0).toUpperCase() + action.slice(1);

// grouped by area: the roles, then each resource with its `<resource>:*` wildcard first
const RESOURCES = [...new Set(PERMISSIONS.map((p) => p.split(":")[0]))];
const SUBJECTS: PickerOption[] = [
  ...ROLES.map((r) => ({
    value: `role:${r}`,
    label: t("keys.role_row", { role: roleLabel(r) }),
    group: t("keys.roles"),
  })),
  ...RESOURCES.flatMap((r) =>
    [`${r}:*`, ...PERMISSIONS.filter((p) => p.startsWith(`${r}:`))].map((p) => ({
      value: `perm:${p}`,
      label: p,
      hint: verb(p.split(":")[1]),
      group: r,
    })),
  ),
];
const SUBJECT_LABEL = new Map(SUBJECTS.map((s) => [s.value, s.label]));

const MATCHER_ITEMS = [
  { value: "", label: t("keys.match_none") },
  ...MATCHERS.map((m) => ({ value: m, label: t(`keys.matcher.${m}` as MessageKey) })),
];

const patternsOf = (row: GrantRow) =>
  row.patterns
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean);

/** The where-picker values of a row: `*`, `p:<project id>`, `e:<env id>`. */
const whereOf = (row: GrantRow) =>
  row.all ? ["*"] : [...row.projects.map((p) => `p:${p}`), ...row.envs.map((e) => `e:${e}`)];

/**
 * The row scope after the picker changed from `prev` to `next`; the newest pick wins over what it overlaps
 * (everywhere drops the rest, a project drops its environments, an environment drops its project).
 */
export function pickWhere(
  org: MeOrg,
  prev: string[],
  next: string[],
): Pick<GrantRow, "all" | "projects" | "envs"> {
  const added = next.filter((v) => !prev.includes(v));
  if (added.includes("*")) return { all: true, projects: [], envs: [] };
  const projectOfEnv = (id: string) =>
    org.projects.find((p) => p.environments.some((e) => e.id === id))?.id;
  let projects = next.filter((v) => v.startsWith("p:")).map((v) => v.slice(2));
  let envs = next.filter((v) => v.startsWith("e:")).map((v) => v.slice(2));
  for (const v of added) {
    const id = v.slice(2);
    if (v.startsWith("p:")) {
      const own = new Set(org.projects.find((p) => p.id === id)?.environments.map((e) => e.id));
      envs = envs.filter((e) => !own.has(e));
    } else projects = projects.filter((p) => p !== projectOfEnv(id));
  }
  return { all: false, projects, envs };
}

function whereOptions(org: MeOrg): PickerOption[] {
  return [
    { value: "*", label: t("keys.everywhere"), group: t("keys.organization") },
    ...org.projects.flatMap((p) => [
      {
        value: `p:${p.id}`,
        label: t("keys.project_all", { project: p.name }),
        group: p.name,
        short: p.name,
      },
      ...p.environments.map((e) => ({
        value: `e:${e.id}`,
        label: `${p.name} · ${e.name}`,
        group: p.name,
        short: `${p.name}/${e.name}`,
      })),
    ]),
  ];
}

/** Where a row applies, short: `Everywhere`, `App`, `App/Prod`. */
function whereText(row: GrantRow, org: MeOrg): string {
  if (row.all) return t("keys.everywhere");
  const names = [
    ...row.projects.map((id) => org.projects.find((p) => p.id === id)?.name ?? id),
    ...row.envs.map((id) => {
      for (const p of org.projects) {
        const e = p.environments.find((x) => x.id === id);
        if (e) return `${p.name}/${e.name}`;
      }
      return id;
    }),
  ];
  return names.join(", ");
}

/** The collapsed row: `flags:write · App/Prod · checkout-*`. */
export function rowSummary(row: GrantRow, org: MeOrg): string {
  return [
    SUBJECT_LABEL.get(row.subject) ?? row.subject,
    whereText(row, org),
    patternsOf(row).join(", "),
  ]
    .filter(Boolean)
    .join(" · ");
}

/** One plain sentence of what a complete row allows: `Read and write flags in App/Prod, flag key checkout-*`. */
export function rowSentence(row: GrantRow, org: MeOrg): string {
  const [kind, ...rest] = row.subject.split(":");
  const what =
    kind === "role"
      ? t("keys.act_as", { role: roleLabel(rest.join(":")) })
      : `${verb(rest[1] ?? "")} ${rest[0]}`;
  const where = row.all
    ? t("keys.everywhere_lc")
    : t("keys.in_where", { where: whereText(row, org) });
  const pats = patternsOf(row);
  const matcher = MATCHER_ITEMS.find((m) => m.value === row.matcher)?.label.toLowerCase();
  return pats.length && matcher
    ? `${what} ${where}, ${t("keys.only_names", { kind: matcher, names: pats.join(", ") })}`
    : `${what} ${where}`;
}

/** Name patterns as chips: Enter, comma or leaving the field adds one; Backspace in an empty field drops the last. */
function PatternInput({
  value,
  onChange,
  disabled,
  label,
}: {
  value: string[];
  onChange: (v: string[]) => void;
  disabled?: boolean;
  label: string;
}) {
  const [text, setText] = useState("");
  const commit = () => {
    const add = text
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s && !value.includes(s));
    if (add.length) onChange([...value, ...add]);
    setText("");
  };
  const onKey = (e: KeyboardEvent<HTMLInputElement>) => {
    if (e.key === "Enter" || e.key === ",") {
      e.preventDefault();
      commit();
    } else if (e.key === "Backspace" && !text && value.length) onChange(value.slice(0, -1));
  };
  return (
    <div
      className={cn(
        "flex min-h-8 min-w-0 flex-1 flex-wrap items-center gap-1 rounded-lg border border-input bg-background px-1.5 py-1 text-sm focus-within:ring-2 focus-within:ring-ring",
        disabled && "opacity-64",
      )}
    >
      {value.map((p) => (
        <span
          key={p}
          className="inline-flex max-w-full items-center gap-0.5 rounded-sm bg-muted ps-1.5 font-mono text-xs leading-5"
        >
          <span className="truncate">{p}</span>
          <button
            type="button"
            disabled={disabled}
            onClick={() => onChange(value.filter((x) => x !== p))}
            aria-label={t("keys.remove_pattern", { pattern: p })}
            className="inline-flex size-5 shrink-0 items-center justify-center rounded-sm text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
          >
            <X aria-hidden className="size-3" />
          </button>
        </span>
      ))}
      <input
        value={text}
        disabled={disabled}
        placeholder={value.length ? "" : "checkout-*"}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={onKey}
        onBlur={commit}
        aria-label={label}
        className="h-6 min-w-16 flex-1 bg-transparent px-1 font-mono text-xs outline-none placeholder:text-gray-600"
      />
    </div>
  );
}

const GRID = "@lg:grid-cols-2 @3xl:grid-cols-[minmax(0,1.1fr)_minmax(0,1fr)_minmax(0,1.5fr)_auto]";

export function GrantEditor({
  org,
  rows,
  onChange,
  disabled,
  presets,
  empty,
  capped,
}: {
  org: MeOrg;
  rows: GrantRow[];
  onChange: (rows: GrantRow[]) => void;
  disabled?: boolean;
  /** one-click starting points (create only): each replaces the rows */
  presets?: { label: string; rows: GrantRow[] }[];
  /** what the key can do with no grant at all (the live summary's empty line) */
  empty: string;
  /** a personal token: grants never go beyond the member's own roles */
  capped?: boolean;
}) {
  // one row is open at a time; a fresh or half-filled row starts open, saved rows start as their summary
  const [open, setOpen] = useState<number | null>(() => {
    const i = rows.findIndex((r) => !r.subject || rowProblem(r));
    return i < 0 ? null : i;
  });
  const set = (i: number, patch: Partial<GrantRow>) =>
    onChange(rows.map((r, j) => (j === i ? { ...r, ...patch } : r)));
  const remove = (i: number) => {
    onChange(rows.filter((_, j) => j !== i));
    setOpen((o) => (o === null || o === i ? null : o > i ? o - 1 : o));
  };
  const where = whereOptions(org);
  const complete = rows.flatMap((r, i) => (r.subject && !rowProblem(r) ? [{ r, i }] : []));

  return (
    <div className="@container flex flex-col gap-2">
      <div className="flex flex-wrap items-center gap-x-3 gap-y-2">
        <h3 className="text-section">{t("keys.grants")}</h3>
        {presets && !disabled && (
          // biome-ignore lint/a11y/useSemanticElements: a group of preset buttons, not a form fieldset
          <div
            role="group"
            aria-label={t("keys.presets")}
            className="ms-auto flex flex-wrap gap-1.5"
          >
            {presets.map((p) => (
              <Button
                key={p.label}
                type="button"
                variant="outline"
                size="xs"
                onClick={() => {
                  onChange(p.rows.map((r) => ({ ...r })));
                  setOpen(null);
                }}
              >
                {p.label}
              </Button>
            ))}
          </div>
        )}
      </div>
      {rows.length > 0 && (
        <div
          aria-hidden
          className={cn("hidden gap-2 px-2 text-muted-foreground text-xs @3xl:grid", GRID)}
        >
          <span>{t("keys.grant_subject")}</span>
          <span>{t("keys.grant_where")}</span>
          <span>{t("keys.names")}</span>
          <span className="w-15" />
        </div>
      )}
      <ul className="flex flex-col gap-1.5" aria-label={t("keys.grants")}>
        {rows.map((row, i) => {
          const n = i + 1;
          const problem = rowProblem(row);
          return (
            // biome-ignore lint/suspicious/noArrayIndexKey: rows have no identity of their own
            <li key={i}>
              {open === i && !disabled ? (
                <div
                  className={cn("grid grid-cols-1 items-center gap-2 rounded-lg border p-2", GRID)}
                >
                  <Picker
                    label={t("keys.subject_of", { n })}
                    placeholder={t("keys.choose_subject")}
                    searchPlaceholder={t("keys.search_permission")}
                    options={SUBJECTS}
                    value={row.subject || null}
                    onChange={(v) => set(i, { subject: v ?? "" })}
                  />
                  <Picker
                    multiple
                    chips
                    label={t("keys.where_of", { n })}
                    placeholder={t("keys.choose_where")}
                    options={where}
                    value={whereOf(row)}
                    onChange={(v) => set(i, pickWhere(org, whereOf(row), v))}
                  />
                  <div className="flex min-w-0 items-start gap-2">
                    <Select
                      items={MATCHER_ITEMS}
                      value={row.matcher}
                      onValueChange={(v) =>
                        set(i, {
                          matcher: (v ?? "") as Matcher | "",
                          ...(v ? {} : { patterns: "" }),
                        })
                      }
                    >
                      <SelectTrigger
                        aria-label={t("keys.matcher_of", { n })}
                        className={row.matcher ? "w-28 min-w-0 shrink-0" : "w-full min-w-0"}
                      >
                        <SelectValue />
                      </SelectTrigger>
                      <SelectPopup>
                        {MATCHER_ITEMS.map((m) => (
                          <SelectItem key={m.value} value={m.value}>
                            {m.label}
                          </SelectItem>
                        ))}
                      </SelectPopup>
                    </Select>
                    {row.matcher && (
                      <PatternInput
                        label={t("keys.patterns_of", { n })}
                        value={patternsOf(row)}
                        onChange={(p) => set(i, { patterns: p.join(", ") })}
                      />
                    )}
                  </div>
                  <div className="flex justify-end gap-1">
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-sm"
                      onClick={() => setOpen(null)}
                      aria-label={t("keys.collapse_row", { n })}
                    >
                      <Check aria-hidden />
                    </Button>
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-sm"
                      onClick={() => remove(i)}
                      aria-label={t("keys.remove_row", { n })}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  </div>
                </div>
              ) : (
                <div className="flex h-9 items-center gap-1 rounded-lg border ps-3 pe-1">
                  <button
                    type="button"
                    disabled={disabled}
                    onClick={() => setOpen(i)}
                    className="flex min-w-0 flex-1 items-center gap-2 self-stretch rounded-sm text-start text-sm outline-none focus-visible:ring-2 focus-visible:ring-ring enabled:cursor-pointer"
                    aria-label={t("keys.edit_row", { n, summary: rowSummary(row, org) })}
                  >
                    <span className="truncate font-mono text-xs">
                      {row.subject ? rowSummary(row, org) : t("keys.row_n", { n })}
                    </span>
                    {problem && (
                      <span className="shrink-0 truncate text-destructive-foreground text-xs">
                        {t(problem)}
                      </span>
                    )}
                  </button>
                  {!disabled && (
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-sm"
                      onClick={() => remove(i)}
                      aria-label={t("keys.remove_row", { n })}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </div>
              )}
            </li>
          );
        })}
      </ul>
      {!disabled && (
        <div>
          <Button
            type="button"
            variant="outline"
            size="sm"
            onClick={() => {
              onChange([...rows, emptyRow()]);
              setOpen(rows.length);
            }}
          >
            <Plus aria-hidden />
            {t("keys.add_row")}
          </Button>
        </div>
      )}
      <section
        aria-label={t("keys.can_do")}
        className="flex flex-col gap-1 rounded-lg border bg-muted/40 px-3 py-2.5 text-body"
      >
        <h4 className="font-medium text-meta text-muted-foreground">{t("keys.can_do")}</h4>
        {complete.length === 0 ? (
          <p>{empty}</p>
        ) : (
          <ul className="flex list-disc flex-col gap-0.5 ps-4">
            {complete.map(({ r, i }) => (
              <li key={i}>{rowSentence(r, org)}</li>
            ))}
          </ul>
        )}
        {capped && complete.length > 0 && (
          <p className="text-meta text-muted-foreground">{t("keys.capped")}</p>
        )}
      </section>
    </div>
  );
}
