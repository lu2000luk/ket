// The composer's Audience step (22 §4, §27): include and exclude part rows (a cohort, an audience list or person
// property rules), `any`/`all` for the include parts, each part's own count from the live estimate, the optional
// KEX condition and sample limit, and the reachable recipients per channel with the top suppression reasons.
import { Filter, ListChecks, Plus, Users, X } from "lucide-react";
import type { ReactNode } from "react";
import { ChoiceField, SuggestField, TextField } from "@/components/insights/fields";
import { parseValue, valueText } from "@/components/insights/filters";
import { useVocab } from "@/components/insights/vocab";
import { CohortPicker, F, label, useScope } from "@/components/marketing/shared";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { useOpQuery } from "@/lib/api";
import {
  type Audience,
  type AudienceList,
  type BlockEstimate,
  type Part,
  type PartKind,
  partKind,
  type Rule,
  ratePct,
} from "@/lib/broadcasts";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { LIST_OPS, NO_VALUE_OPS, OPS } from "@/lib/insights/ast";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

const KIND_ICON: Record<PartKind, ReactNode> = {
  cohort: <Users aria-hidden />,
  list: <ListChecks aria-hidden />,
  filter: <Filter aria-hidden />,
};

const newPart = (k: PartKind): Part =>
  k === "cohort"
    ? { cohort: "" }
    : k === "list"
      ? { list: "" }
      : { filter: [{ prop: "", op: "eq", value: "" }] };

/** The env's audience lists for a picker. */
export function useLists() {
  const { project, env } = useScope();
  return useOpQuery<{ audience_lists: AudienceList[] }>(
    "audience_lists.list",
    { env_id: env.id, limit: 200 },
    { enabled: can(project, "messaging:read"), staleTime: 30_000 },
  );
}

export function AudienceBuilder({
  audience: a,
  onChange,
  estimate,
  pending,
  readOnly,
}: {
  audience: Audience;
  onChange: (a: Audience) => void;
  estimate: BlockEstimate | undefined;
  pending: boolean;
  readOnly?: boolean;
}) {
  const set = (p: Partial<Audience>) => onChange({ ...a, ...p });
  return (
    <div className="flex min-w-0 flex-col gap-5">
      <PartGroup
        title={t("bc.include")}
        parts={a.include}
        counts={estimate?.parts.include}
        pending={pending}
        readOnly={readOnly}
        onChange={(include) => set({ include })}
        header={
          a.include.length > 1 && (
            <Tabs value={a.match} onValueChange={(v) => set({ match: v as Audience["match"] })}>
              <TabsList variant="segmented" aria-label={t("bc.match")}>
                <TabsTab value="any">{t("bc.match_any")}</TabsTab>
                <TabsTab value="all">{t("bc.match_all")}</TabsTab>
              </TabsList>
            </Tabs>
          )
        }
      />
      <PartGroup
        title={t("bc.exclude")}
        parts={a.exclude}
        counts={estimate?.parts.exclude}
        pending={pending}
        readOnly={readOnly}
        onChange={(exclude) => set({ exclude })}
      />
      <OptionalFields>
        <OptionalField label={t("bc.where")} set={!!a.where}>
          <F label={t("bc.where")} hint={t("bc.where_hint")}>
            <Input
              className="font-mono"
              value={a.where ?? ""}
              readOnly={readOnly}
              placeholder="user.props.locale != 'fr'"
              onChange={(e) => set({ where: e.target.value || null })}
            />
          </F>
        </OptionalField>
        <OptionalField label={t("bc.limit")} set={a.limit != null}>
          <div className="grid gap-4 sm:grid-cols-2">
            <F label={t("bc.limit")} hint={t("bc.limit_hint")}>
              <Input
                type="number"
                min={1}
                value={a.limit ?? ""}
                readOnly={readOnly}
                onChange={(e) => set({ limit: e.target.value ? Number(e.target.value) : null })}
              />
            </F>
            <F label={t("bc.sample_seed")}>
              <Input
                className="font-mono"
                value={a.sample_seed ?? ""}
                readOnly={readOnly}
                placeholder="december"
                onChange={(e) => set({ sample_seed: e.target.value || null })}
              />
            </F>
          </div>
        </OptionalField>
      </OptionalFields>
    </div>
  );
}

function PartGroup({
  title,
  parts,
  counts,
  pending,
  readOnly,
  onChange,
  header,
}: {
  title: string;
  parts: Part[];
  counts: number[] | undefined;
  pending: boolean;
  readOnly?: boolean;
  onChange: (p: Part[]) => void;
  header?: ReactNode;
}) {
  return (
    <fieldset className="flex min-w-0 flex-col gap-2">
      <div className="flex min-h-7 items-center justify-between gap-2">
        <legend className="font-medium text-body">{title}</legend>
        {header}
      </div>
      {parts.length > 0 && (
        <ul className="flex flex-col gap-2" aria-label={title}>
          {parts.map((p, i) => (
            <PartRow
              // parts have no ids; their position is their identity while editing
              // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
              key={i}
              part={p}
              count={counts?.[i]}
              pending={pending}
              readOnly={readOnly}
              name={`${title} ${i + 1}`}
              onChange={(np) => onChange(parts.map((x, j) => (j === i ? np : x)))}
              onRemove={() => onChange(parts.filter((_, j) => j !== i))}
            />
          ))}
        </ul>
      )}
      {!readOnly && (
        <Menu>
          <MenuTrigger
            render={
              <Button
                variant="outline"
                size="xs"
                className="self-start"
                aria-label={t("bc.add_part_to", { group: title })}
              />
            }
          >
            <Plus aria-hidden />
            {t("bc.add_part")}
          </MenuTrigger>
          <MenuPopup align="start">
            {(["cohort", "list", "filter"] as const).map((k) => (
              <MenuItem key={k} onClick={() => onChange([...parts, newPart(k)])}>
                {KIND_ICON[k]}
                {t(`bc.part_${k}` as MessageKey)}
              </MenuItem>
            ))}
          </MenuPopup>
        </Menu>
      )}
    </fieldset>
  );
}

function PartRow({
  part,
  count,
  pending,
  readOnly,
  name,
  onChange,
  onRemove,
}: {
  part: Part;
  count: number | undefined;
  pending: boolean;
  readOnly?: boolean;
  name: string;
  onChange: (p: Part) => void;
  onRemove: () => void;
}) {
  const kind = partKind(part);
  return (
    <li className="flex min-w-0 items-start gap-2 rounded-lg bg-muted/60 p-2">
      <span
        className="mt-1.5 inline-flex shrink-0 text-muted-foreground [&_svg]:size-4"
        title={t(`bc.part_${kind}` as MessageKey)}
      >
        {KIND_ICON[kind]}
      </span>
      <div className="min-w-0 flex-1">
        {"cohort" in part ? (
          <CohortPicker
            label={name}
            value={part.cohort || null}
            onChange={(v) => onChange({ cohort: v ?? "" })}
          />
        ) : "list" in part ? (
          <ListPicker
            label={name}
            value={part.list || null}
            onChange={(v) => onChange({ list: v ?? "" })}
          />
        ) : (
          <RuleRows
            rules={part.filter}
            readOnly={readOnly}
            onChange={(filter) => onChange({ filter })}
          />
        )}
      </div>
      <span
        className="mt-1.5 min-w-16 shrink-0 text-end text-meta text-muted-foreground tabular-nums"
        title={count != null ? formatNumber(count) : undefined}
      >
        <span className="sr-only">{t("bc.part_count")} </span>
        {count != null ? (
          formatNumber(count)
        ) : pending ? (
          <Skeleton className="ms-auto h-4 w-10" />
        ) : (
          "—"
        )}
      </span>
      {!readOnly && (
        <Button
          variant="ghost"
          size="icon-sm"
          aria-label={t("bc.remove_part", { name })}
          onClick={onRemove}
        >
          <X aria-hidden />
        </Button>
      )}
    </li>
  );
}

function ListPicker({
  label: l,
  value,
  onChange,
}: {
  label: string;
  value: string | null;
  onChange: (v: string | null) => void;
}) {
  const q = useLists();
  const options = (q.data?.audience_lists ?? []).map((x) => ({
    value: x.id,
    label: x.name,
    hint: formatNumber(x.size),
  }));
  if (value && !options.some((o) => o.value === value))
    options.push({ value, label: value, hint: "" });
  return (
    <Picker
      label={l}
      className="w-full"
      placeholder={t("bc.pick_list")}
      empty={t("bc.no_lists")}
      options={options}
      value={value}
      onChange={onChange}
    />
  );
}

/** Person property rules of a filter part; all of them must hold. */
function RuleRows({
  rules,
  readOnly,
  onChange,
}: {
  rules: Rule[];
  readOnly?: boolean;
  onChange: (r: Rule[]) => void;
}) {
  const { project, env } = useScope();
  const vocab = useVocab(project, env);
  return (
    <div className="flex min-w-0 flex-col gap-2">
      {rules.map((r, i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
        <div key={i} className="flex min-w-0 flex-wrap items-end gap-2">
          <SuggestField
            label={t("filter.prop")}
            hideLabel
            value={r.prop}
            items={vocab.props}
            placeholder={t("bc.property")}
            onChange={(prop) => onChange(rules.map((x, j) => (j === i ? { ...x, prop } : x)))}
            className="w-44"
          />
          <ChoiceField
            label={t("filter.op")}
            hideLabel
            value={r.op}
            options={OPS.map((o) => ({ value: o, label: t(`filter.op.${o}` as MessageKey) }))}
            onChange={(op) =>
              onChange(
                rules.map((x, j) =>
                  j === i ? { ...x, op, value: parseValue(op, valueText(x.value)) } : x,
                ),
              )
            }
            className="w-32"
          />
          {!NO_VALUE_OPS.has(r.op) && (
            <TextField
              label={t("filter.value")}
              hideLabel
              value={valueText(r.value)}
              placeholder={LIST_OPS.has(r.op) ? t("filter.list_hint") : t("bc.value")}
              onChange={(text) =>
                onChange(
                  rules.map((x, j) => (j === i ? { ...x, value: parseValue(x.op, text) } : x)),
                )
              }
              className="min-w-28 flex-1"
            />
          )}
          {!readOnly && rules.length > 1 && (
            <Button
              variant="ghost"
              size="icon-sm"
              aria-label={t("filter.remove", { n: i + 1 })}
              onClick={() => onChange(rules.filter((_, j) => j !== i))}
            >
              <X aria-hidden />
            </Button>
          )}
        </div>
      ))}
      {!readOnly && (
        <Button
          variant="ghost"
          size="xs"
          className="self-start"
          onClick={() => onChange([...rules, { prop: "", op: "eq", value: "" }])}
        >
          <Plus aria-hidden />
          {t("bc.and_rule")}
        </Button>
      )}
    </div>
  );
}

/** Reachable recipients per channel from the estimate's sample, with the top suppression reasons. */
export function ReachTable({
  estimate: e,
  pending,
}: {
  estimate: BlockEstimate | undefined;
  pending: boolean;
}) {
  if (!e)
    return pending ? (
      <div className="flex flex-col gap-2">
        <Skeleton className="h-9 w-full" />
        <Skeleton className="h-9 w-full" />
      </div>
    ) : null;
  return (
    <div className={cn("flex min-w-0 flex-col gap-2 transition-opacity", pending && "opacity-70")}>
      <h3 className="font-medium text-body">{t("bc.reachable")}</h3>
      <ul className="flex flex-col divide-y rounded-lg border">
        {e.channels.map((c) => (
          <li key={c.channel} className="flex min-w-0 flex-col gap-1 px-3 py-2">
            <div className="flex min-w-0 items-center justify-between gap-3">
              <span className="truncate font-medium text-body">{label("channel", c.channel)}</span>
              <span className="shrink-0 text-body tabular-nums">
                {formatNumber(c.reachable)}
                <span className="ms-1.5 text-meta text-muted-foreground">
                  ±{formatNumber(Math.round((c.interval[1] - c.interval[0]) / 2))} ·{" "}
                  {ratePct(c.rate)}
                </span>
              </span>
            </div>
            {c.suppressed.length > 0 && (
              <ul className="flex flex-wrap gap-x-3 gap-y-0.5 text-meta text-muted-foreground">
                {c.suppressed.map((s) => (
                  <li key={s.reason} className="tabular-nums">
                    {label("reason", s.reason)} {formatNumber(s.recipients)}
                  </li>
                ))}
              </ul>
            )}
          </li>
        ))}
      </ul>
      <p className="text-meta text-muted-foreground">
        {t("bc.sampled", { n: formatNumber(e.sample) })}
      </p>
    </div>
  );
}
