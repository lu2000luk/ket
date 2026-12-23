// The share editor (21 §8.1, §16): what another Ket instance gets. Projects and environments, data kinds with a KEX
// row filter each (tested on the newest rows: which ones pass), the Ops, what the peer may push here, personal data,
// limits and expiry. It builds the `ket_shares.create` / `.update` input; `ket_shares.preview` checks it as it changes.
import { type FormEvent, useMemo, useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { KexField, kexError } from "@/components/kex-field";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { StatusBadge } from "@/components/status-badge";
import { ToggleChips } from "@/components/toggle-chips";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Label } from "@/components/ui/label";
import { Picker } from "@/components/ui/picker";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Sheet,
  SheetBody,
  SheetClose,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import type { MeOrg } from "@/lib/session";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";
import { OpsPicker } from "./ops-picker";
import {
  DATA_KINDS,
  envOptions,
  type KetShare,
  kindName,
  type Limits,
  PUSH_KINDS,
  type Push,
  ROW_KINDS,
  SAMPLED,
} from "./types";

export interface ShareDraft {
  name: string;
  description: string;
  /** null: all */
  projects: string[] | null;
  envs: string[] | null;
  kinds: string[];
  filters: Record<string, string>;
  mode: "read" | "read_write";
  ops: string[] | null;
  destructive: boolean;
  push: Push;
  pii: "masked" | "raw";
  sql: boolean;
  limits: Partial<Record<keyof Limits, string>>;
  ips: string;
  expires: string;
}

export const emptyShare = (): ShareDraft => ({
  name: "",
  description: "",
  projects: null,
  envs: null,
  kinds: ["events"],
  filters: {},
  mode: "read",
  ops: null,
  destructive: false,
  push: {},
  pii: "masked",
  sql: false,
  limits: {},
  ips: "",
  expires: "",
});

/** [default, min, max] of `Ket.Peering.Share.limits/0`; op-inputs.test.ts fails when they drift */
export const DEFAULT_LIMITS: Record<keyof Limits, [number, number, number]> = {
  requests_per_min: [600, 60, 100_000],
  concurrent_queries: [4, 1, 64],
  export_rows_per_min: [1_000_000, 1, 100_000_000],
  push_events_per_s: [5000, 1, 1_000_000],
};
const LIMITS = Object.keys(DEFAULT_LIMITS) as (keyof Limits)[];

export const draftOfShare = (s: KetShare): ShareDraft => ({
  name: s.name,
  description: s.description ?? "",
  projects: s.projects === "*" ? null : s.projects,
  envs: s.envs === "*" ? null : s.envs,
  kinds: s.data_kinds,
  filters: s.row_filters,
  mode: s.mode,
  ops: s.ops,
  destructive: s.allow_destructive,
  push: s.push,
  pii: s.pii,
  sql: s.sql,
  limits: Object.fromEntries(
    LIMITS.filter((k) => s.limits[k] !== DEFAULT_LIMITS[k][0]).map((k) => [k, String(s.limits[k])]),
  ),
  ips: s.ip_allow.join("\n"),
  expires: s.expires_at?.slice(0, 10) ?? "",
});

/** The Op's fields of a draft; filters of kinds no longer shared are left out. */
export function shareInput(d: ShareDraft) {
  const filters = Object.fromEntries(
    Object.entries(d.filters)
      .filter(([k, v]) => d.kinds.includes(k) && v.trim())
      .map(([k, v]) => [k, v.trim()]),
  );
  return {
    name: d.name.trim(),
    description: d.description.trim() || null,
    projects: d.projects ?? "*",
    envs: d.envs ?? "*",
    data_kinds: d.kinds,
    row_filters: filters,
    mode: d.mode,
    ops: d.ops?.length ? d.ops : null,
    allow_destructive: d.mode === "read_write" && d.destructive,
    push: Object.fromEntries(
      Object.entries(d.push)
        .filter(([, p]) => p.env_id)
        .map(([k, p]) => [
          k,
          { env_id: p.env_id, ...(p.filter?.trim() ? { filter: p.filter.trim() } : {}) },
        ]),
    ),
    pii: d.pii,
    sql: d.sql,
    limits: Object.fromEntries(
      Object.entries(d.limits)
        .filter(([, v]) => v)
        .map(([k, v]) => [k, Number(v)]),
    ),
    ip_allow: d.ips
      .split("\n")
      .map((x) => x.trim())
      .filter(Boolean),
    // a day counts whole
    expires_at: d.expires ? `${d.expires}T23:59:59Z` : null,
  };
}

type Preview = {
  variables: Record<string, Record<string, string>>;
  filter_errors: Record<string, string>;
  sample: {
    data_kind: string;
    checked: number;
    passed: number;
    rows: { passes: boolean; row: Record<string, unknown> }[];
  } | null;
};

const today = () => new Date().toISOString().slice(0, 10);

export function ShareSheet({
  org,
  editing,
  onClose,
  onCreated,
}: {
  org: MeOrg;
  editing: KetShare | "new" | null;
  onClose: () => void;
  /** the new share and its key, shown once */
  onCreated: (share: KetShare, key: string) => void;
}) {
  return (
    <Sheet open={editing !== null} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup className="[--sheet-w:44rem]">
        {editing !== null && (
          <ShareForm org={org} editing={editing} onClose={onClose} onCreated={onCreated} />
        )}
      </SheetPopup>
    </Sheet>
  );
}

function ShareForm({
  org,
  editing,
  onClose,
  onCreated,
}: {
  org: MeOrg;
  editing: KetShare | "new";
  onClose: () => void;
  onCreated: (share: KetShare, key: string) => void;
}) {
  const isNew = editing === "new";
  const [d, setD] = useState(() => (isNew ? emptyShare() : draftOfShare(editing)));
  const set = <K extends keyof ShareDraft>(k: K, v: ShareDraft[K]) =>
    setD((x) => ({ ...x, [k]: v }));
  const create = useOpMutation<{ share: KetShare; key: string }>("ket_shares.create", {
    onSuccess: (r) => onCreated(r.share, r.key),
  });
  const update = useOpMutation<KetShare>("ket_shares.update", { onSuccess: onClose });
  const save = isNew ? create : update;
  const input = shareInput(d);
  const settled = useDebounced(
    JSON.stringify({
      data_kinds: input.data_kinds,
      row_filters: input.row_filters,
      mode: input.mode,
      allow_destructive: input.allow_destructive,
      sql: input.sql,
    }),
    300,
  );
  const draft = useMemo(() => ({ org_id: org.id, ...JSON.parse(settled) }), [org.id, settled]);
  const preview = useOpQuery<Preview>(
    "ket_shares.preview",
    { ...draft, limit: 1 },
    { placeholderData: (p) => p, retry: false },
  );
  const envs = envOptions(org, d.projects ?? "*");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (isNew) {
      const { description, ops, expires_at, ...rest } = input;
      create.mutate({
        org_id: org.id,
        ...rest,
        ...(description ? { description } : {}),
        ...(ops ? { ops } : {}),
        ...(expires_at ? { expires_at } : {}),
      });
    } else {
      const { expires_at, ...rest } = input;
      // a pairing ends at a time of day: the date alone would prolong it to the end of that day
      const ends = d.expires === draftOfShare(editing).expires ? {} : { expires_at };
      update.mutate({ org_id: org.id, share_id: editing.id, ...rest, ...ends });
    }
  };
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetHeader>
        <SheetTitle>{isNew ? t("ks.new") : t("ks.edit")}</SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        <Field>
          <FieldLabel>{t("ks.name")}</FieldLabel>
          <Input
            required
            maxLength={200}
            placeholder={t("ks.name_example")}
            value={d.name}
            onChange={(e) => set("name", e.target.value)}
          />
        </Field>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("ks.projects")}</FieldLabel>
            <Picker
              multiple
              chips
              label={t("ks.projects")}
              placeholder={t("ks.all_projects")}
              className="w-full"
              value={d.projects ?? []}
              options={org.projects.map((p) => ({ value: p.id, label: p.name }))}
              onChange={(v) => {
                const projects = v.length ? v : null;
                const kept = envOptions(org, projects ?? "*").map((o) => o.value);
                const left = d.envs?.filter((e) => kept.includes(e));
                setD((x) => ({ ...x, projects, envs: left?.length ? left : null }));
              }}
            />
          </Field>
          <Field>
            <FieldLabel>{t("ks.envs")}</FieldLabel>
            <Picker
              multiple
              chips
              label={t("ks.envs")}
              placeholder={t("ks.all_envs")}
              className="w-full"
              value={d.envs ?? []}
              options={envs}
              onChange={(v) => set("envs", v.length ? v : null)}
            />
          </Field>
        </div>
        <ToggleChips
          label={t("ks.data")}
          value={d.kinds}
          onChange={(v) => set("kinds", v)}
          options={DATA_KINDS.map((k) => ({ value: k, label: kindName(k) }))}
        />
        {d.kinds.some((k) => ROW_KINDS.includes(k)) && (
          <OptionalFields>
            {d.kinds
              .filter((k) => ROW_KINDS.includes(k))
              .map((k) => (
                <OptionalField
                  key={k}
                  label={t("ks.filter_of", { kind: kindName(k) })}
                  set={!!d.filters[k]}
                >
                  <RowFilter
                    kind={k}
                    value={d.filters[k] ?? ""}
                    onChange={(v) => set("filters", { ...d.filters, [k]: v })}
                    variables={preview.data?.variables[k]}
                    error={preview.data?.filter_errors[k]}
                    draft={draft}
                    envs={envs.filter((e) => !d.envs || d.envs.includes(e.value))}
                  />
                </OptionalField>
              ))}
          </OptionalFields>
        )}
        <Field>
          <FieldLabel render={<span />} nativeLabel={false}>
            {t("ks.mode")}
          </FieldLabel>
          <SegmentedControl role="group" aria-label={t("ks.mode")}>
            {(["read", "read_write"] as const).map((m) => (
              <SegmentedControlItem
                key={m}
                aria-pressed={d.mode === m}
                data-pressed={d.mode === m ? "" : undefined}
                onClick={() => set("mode", m)}
              >
                {t(`ks.mode.${m}`)}
              </SegmentedControlItem>
            ))}
          </SegmentedControl>
        </Field>
        {d.mode === "read_write" && (
          <Toggle
            label={t("ks.destructive")}
            help={t("ks.destructive_help")}
            checked={d.destructive}
            onChange={(v) => set("destructive", v)}
          />
        )}
        <div className="flex flex-col gap-3">
          <div className="flex items-center justify-between gap-3">
            <span className="font-medium text-muted-foreground text-sm/4">{t("ks.ops")}</span>
            <SegmentedControl role="group" aria-label={t("ks.ops")} size="sm">
              {[true, false].map((auto) => (
                <SegmentedControlItem
                  key={String(auto)}
                  aria-pressed={(d.ops === null) === auto}
                  data-pressed={(d.ops === null) === auto ? "" : undefined}
                  onClick={() => set("ops", auto ? null : (d.ops ?? []))}
                >
                  {auto ? t("ks.ops_auto") : t("ks.ops_pick")}
                </SegmentedControlItem>
              ))}
            </SegmentedControl>
          </div>
          {d.ops !== null && (
            <OpsPicker draft={draft} value={d.ops} onChange={(ops) => set("ops", ops)} />
          )}
        </div>
        <Field>
          <FieldLabel>{t("ks.pii")}</FieldLabel>
          <Choice
            label={t("ks.pii")}
            className="w-full sm:w-64"
            value={d.pii}
            options={[
              { value: "masked", label: t("ks.pii.masked") },
              { value: "raw", label: t("ks.pii.raw") },
            ]}
            onChange={(v) => {
              const pii = v as ShareDraft["pii"];
              // SQL results cannot be masked
              setD((x) => ({ ...x, pii, sql: pii === "raw" && x.sql }));
            }}
          />
        </Field>
        <Toggle
          label={t("ks.sql")}
          help={d.pii === "raw" ? undefined : t("ks.sql_needs_raw")}
          checked={d.sql}
          disabled={d.pii !== "raw"}
          onChange={(v) => set("sql", v)}
        />
        <OptionalFields>
          <OptionalField label={t("ks.description")} set={!!d.description}>
            <Field>
              <FieldLabel>{t("ks.description")}</FieldLabel>
              <Textarea
                maxLength={2000}
                value={d.description}
                onChange={(e) => set("description", e.target.value)}
              />
            </Field>
          </OptionalField>
          <OptionalField label={t("ks.push")} set={Object.keys(d.push).length > 0}>
            <PushTargets value={d.push} onChange={(v) => set("push", v)} envs={envOptions(org)} />
          </OptionalField>
          <OptionalField label={t("ks.expires")} set={!!d.expires}>
            <Field>
              <FieldLabel>{t("ks.expires")}</FieldLabel>
              <Input
                type="date"
                min={today()}
                className="w-48"
                value={d.expires}
                onChange={(e) => set("expires", e.target.value)}
              />
            </Field>
          </OptionalField>
          <OptionalField label={t("ks.ips")} set={!!d.ips}>
            <Field>
              <FieldLabel>{t("ks.ips")}</FieldLabel>
              <Textarea
                className="font-mono"
                placeholder={"203.0.113.0/24"}
                value={d.ips}
                onChange={(e) => set("ips", e.target.value)}
              />
              <FieldDescription>{t("ks.ips_help")}</FieldDescription>
            </Field>
          </OptionalField>
          <OptionalField label={t("ks.limits")} set={Object.keys(d.limits).length > 0}>
            <div className="grid gap-3 sm:grid-cols-2">
              {LIMITS.map((k) => (
                <Field key={k}>
                  <FieldLabel>{t(`ks.limit.${k}`)}</FieldLabel>
                  <Input
                    type="number"
                    min={DEFAULT_LIMITS[k][1]}
                    max={DEFAULT_LIMITS[k][2]}
                    placeholder={formatNumber(DEFAULT_LIMITS[k][0])}
                    value={d.limits[k] ?? ""}
                    onChange={(e) => set("limits", { ...d.limits, [k]: e.target.value })}
                  />
                </Field>
              ))}
            </div>
          </OptionalField>
        </OptionalFields>
      </SheetBody>
      <SheetFooter>
        {!!save.error && <ErrorFix error={save.error} className="me-auto" />}
        <SheetClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </SheetClose>
        <Button
          type="submit"
          loading={save.isPending}
          disabled={
            Object.keys(preview.data?.filter_errors ?? {}).length > 0 ||
            d.kinds.length + Object.keys(d.push).length === 0 ||
            // no pattern at all would mean every read Op
            d.ops?.length === 0
          }
        >
          {isNew ? t("ks.create") : t("common.save")}
        </Button>
      </SheetFooter>
    </form>
  );
}

function Toggle({
  label,
  help,
  checked,
  disabled,
  onChange,
}: {
  label: string;
  help?: string;
  checked: boolean;
  disabled?: boolean;
  onChange: (v: boolean) => void;
}) {
  return (
    <Label className="flex items-center justify-between gap-4 font-normal">
      <span className="flex flex-col gap-0.5">
        <span className="font-medium text-body">{label}</span>
        {help && <span className="text-meta text-muted-foreground">{help}</span>}
      </span>
      <Switch checked={checked} disabled={disabled} onCheckedChange={onChange} />
    </Label>
  );
}

/** One data kind's row filter and what it does to the newest rows of an environment. */
function RowFilter({
  kind,
  value,
  onChange,
  variables,
  error,
  draft,
  envs,
}: {
  kind: string;
  value: string;
  onChange: (v: string) => void;
  variables?: Record<string, string>;
  error?: string;
  draft: Record<string, unknown>;
  envs: { value: string; label: string; group: string }[];
}) {
  const [env, setEnv] = useState<string | null>(null);
  const testable = SAMPLED.includes(kind);
  const at = envs.some((e) => e.value === env) ? env : (envs[0]?.value ?? null);
  const test = useOpMutation<Preview>("ket_shares.preview");
  const s = test.data?.sample;
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <KexField
        label={t("ks.filter_label", { kind: kindName(kind) })}
        value={value}
        onChange={(v) => {
          test.reset();
          onChange(v);
        }}
        variables={variables}
        error={kexError(error)}
        hint={t("ks.filter_hint")}
      />
      {testable && at && (
        <div className="flex flex-wrap items-center gap-2">
          <Picker
            size="sm"
            className="w-56"
            label={t("ks.test_env")}
            value={at}
            options={envs}
            onChange={(v) => setEnv(v)}
          />
          <Button
            type="button"
            size="sm"
            variant="outline"
            loading={test.isPending}
            disabled={!!error}
            onClick={() =>
              test.mutate({
                ...draft,
                row_filters: value.trim() ? { [kind]: value.trim() } : {},
                env_id: at,
                sample: kind,
                limit: 1,
              })
            }
          >
            {t("ks.test")}
          </Button>
          {s && (
            <span role="status" className="text-body tabular-nums">
              {s.checked === 0
                ? t("ks.test_empty")
                : t("ks.test_result", { n: formatNumber(s.passed), of: formatNumber(s.checked) })}
            </span>
          )}
        </div>
      )}
      {test.isError && <ErrorFix error={test.error} />}
      {s && s.rows.length > 0 && (
        <ul className="flex max-h-64 min-w-0 flex-col divide-y overflow-y-auto rounded-lg border px-3">
          {s.rows.map((r, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: a sample has no order of its own
            <li key={i} className={cn("py-0.5", !r.passes && "text-muted-foreground")}>
              <Disclosure
                panelClassName="pb-2"
                title={
                  <span className="flex min-w-0 items-center gap-2">
                    <StatusBadge
                      tone={r.passes ? "success" : "neutral"}
                      label={r.passes ? t("ks.passes") : t("ks.left_out")}
                    />
                    <span
                      className={cn("truncate font-mono text-mono", !r.passes && "line-through")}
                    >
                      {rowTitle(r.row)}
                    </span>
                  </span>
                }
              >
                <JsonInspector value={r.row} label={kindName(kind)} framed={false} />
              </Disclosure>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

const rowTitle = (row: Record<string, unknown>) =>
  [row.service_name, row.event ?? row.name ?? row.body].filter(Boolean).join(" · ") || "—";

/** What the peer may send here: each kind into one environment, with an optional filter. */
function PushTargets({
  value,
  onChange,
  envs,
}: {
  value: Push;
  onChange: (v: Push) => void;
  envs: { value: string; label: string; group: string }[];
}) {
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <ToggleChips
        label={t("ks.push")}
        value={Object.keys(value)}
        options={PUSH_KINDS.map((k) => ({ value: k, label: kindName(k) }))}
        onChange={(kinds) =>
          onChange(
            Object.fromEntries(kinds.map((k) => [k, value[k] ?? { env_id: envs[0]?.value ?? "" }])),
          )
        }
      />
      {Object.entries(value).map(([k, p]) => (
        <div
          key={k}
          className="grid grid-cols-[6rem_minmax(0,1fr)_minmax(0,1.5fr)] items-center gap-2"
        >
          <span className="text-body">{kindName(k)}</span>
          <Picker
            label={t("ks.push_into", { kind: kindName(k) })}
            value={p.env_id || null}
            options={envs}
            onChange={(v) => onChange({ ...value, [k]: { ...p, env_id: v ?? "" } })}
          />
          <Input
            aria-label={t("ks.push_filter", { kind: kindName(k) })}
            placeholder={t("ks.push_filter_hint")}
            className="font-mono"
            value={p.filter ?? ""}
            onChange={(e) => onChange({ ...value, [k]: { ...p, filter: e.target.value } })}
          />
        </div>
      ))}
    </div>
  );
}
