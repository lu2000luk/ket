// Ad spend settings (22 §10.7, R-41b, #423): utm_source aliases per platform, the report's default goals and KPI
// strip, the mapping coverage target and the test-account filter.
import { createFileRoute } from "@tanstack/react-router";
import { Plus, X } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { SuggestField, TextField, ToggleRow } from "@/components/insights/fields";
import { FilterList } from "@/components/insights/filters";
import { useVocab, type Vocab } from "@/components/insights/vocab";
import {
  kpiOptions,
  platformName,
  type SpendSettings,
  spendCrumbs,
  spendTabs,
} from "@/components/marketing/ad-spend";
import { useScope } from "@/components/marketing/shared";
import {
  ConfirmButton,
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Switch } from "@/components/ui/switch";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { InsightFilter } from "@/lib/insights/types";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/attribution/spend/settings")({
  head: () => ({ meta: [{ title: `${t("mk.spend_settings")} · Ket` }] }),
  component: SpendSettingsPage,
});

const aliasField = (p: string) => `alias:${p}`;

function SpendSettingsPage() {
  const { org, project, env } = useScope();
  const allowed = can(project, "ad_spend:read");
  const q = useOpQuery<SpendSettings>(
    "ad_spend_settings.get",
    { env_id: env.id },
    { enabled: allowed },
  );
  if (!allowed) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  return (
    <SettingsPage title={t("mk.ad_spend")} tabs={spendTabs(base)} breadcrumb={spendCrumbs(base)}>
      <Loaded q={q}>{(s) => <Forms s={s} />}</Loaded>
    </SettingsPage>
  );
}

function Forms({ s }: { s: SpendSettings }) {
  const { env, project } = useScope();
  const write = can(project, "ad_spend:write");
  const save = useSave("ad_spend_settings.update");
  const platforms = [
    ...new Set([...Object.keys(s.default_aliases), ...Object.keys(s.source_aliases)]),
  ].sort();
  const aliasValues = Object.fromEntries(
    platforms.map((p) => [aliasField(p), s.source_aliases[p] ?? []]),
  );
  const reportFields: FieldSpec[] = [
    {
      name: "kpis",
      label: t("mk.spend_kpis"),
      kind: "lines",
      help: t("mk.spend_kpis_help", {
        list: kpiOptions([{ key: "<goal key>" }]).join(", "),
      }),
    },
    {
      name: "match_coverage_target",
      label: t("mk.spend_coverage_target"),
      kind: "number",
      min: 0,
      max: 100,
      step: 1,
      help: t("mk.spend_coverage_target_help"),
    },
  ];
  const vocab = useVocab(project, env);
  return (
    <>
      <Section
        title={t("mk.spend_aliases")}
        variant="flush"
        wide
        actions={
          write &&
          s.aliases_customized && (
            <ConfirmButton
              label={t("mk.spend_aliases_reset")}
              title={t("mk.spend_aliases_reset")}
              description={t("mk.spend_aliases_reset_body")}
              variant="outline"
              pending={save.isPending}
              onConfirm={() => save.mutate({ env_id: env.id, reset_aliases: true })}
            />
          )
        }
      >
        <SettingsForm
          key={JSON.stringify(s.source_aliases)}
          disabled={!write}
          pending={save.isPending}
          value={aliasValues}
          fields={platforms.map((p) => ({
            name: aliasField(p),
            label: platformName(p),
            kind: "lines",
          }))}
          onSave={(c) => {
            const next = Object.fromEntries(
              platforms.map((p) => [
                p,
                (c[aliasField(p)] as string[] | undefined) ?? s.source_aliases[p] ?? [],
              ]),
            );
            save.mutate({ env_id: env.id, source_aliases: next });
          }}
        />
      </Section>
      <Section title={t("mk.spend_goals")} variant="flush" wide>
        <GoalsForm
          key={JSON.stringify(s.goals)}
          goals={s.goals as Goal[]}
          vocab={vocab}
          write={write}
          pending={save.isPending}
          onSave={(goals) => save.mutate({ env_id: env.id, goals })}
        />
      </Section>
      <Section title={t("mk.spend_report_defaults")} variant="flush" wide>
        <SettingsForm
          key={JSON.stringify([s.kpis, s.match_coverage_target])}
          disabled={!write}
          pending={save.isPending}
          value={s as unknown as Record<string, unknown>}
          fields={reportFields}
          onSave={(c) => save.mutate({ env_id: env.id, ...c })}
        />
      </Section>
      <Section title={t("mk.test_accounts")} variant="flush" wide>
        <TestAccountsForm
          key={JSON.stringify([s.filter_test_accounts, s.test_account_filters])}
          s={s}
          vocab={vocab}
          write={write}
          pending={save.isPending}
          onSave={(c) => save.mutate({ env_id: env.id, ...c })}
        />
      </Section>
    </>
  );
}

/** A stored goal; table and saved goals (set through the API) are kept as they are. */
type Goal = {
  key?: string;
  name?: string;
  kind?: string;
  event?: string;
  table?: string;
  revenue?: boolean;
  customer?: boolean;
  value_property?: string | null;
  filters?: InsightFilter[];
} & Record<string, unknown>;

/** Event goals need an event; at most one goal is the revenue goal and one the customer goal. */
function goalsValid(goals: Goal[]): boolean {
  return (
    goals.length >= 1 &&
    goals.length <= 10 &&
    goals.every((g) => (g.kind ?? "event") !== "event" || !!g.event?.trim()) &&
    goals.filter((g) => g.revenue).length <= 1 &&
    goals.filter((g) => g.customer).length <= 1
  );
}

/** The card body plus the settings save bar, for editors that are not a field-spec form. */
function EditorForm({
  write,
  pending,
  dirty,
  valid,
  onSave,
  onReset,
  children,
}: {
  write: boolean;
  pending: boolean;
  dirty: boolean;
  valid: boolean;
  onSave: () => void;
  onReset: () => void;
  children: ReactNode;
}) {
  return (
    <form
      data-slot="settings-form"
      className="flex flex-col"
      onSubmit={(e: FormEvent) => {
        e.preventDefault();
        onSave();
      }}
    >
      <fieldset disabled={!write} className="flex flex-col gap-4 p-4">
        {children}
      </fieldset>
      {write && (
        <div className="flex min-h-12 flex-wrap items-center justify-between gap-x-4 gap-y-2 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          <p className="min-w-0 text-meta text-muted-foreground" aria-live="polite">
            {dirty ? t("settings.unsaved") : null}
          </p>
          <div className="ms-auto flex items-center gap-2">
            {dirty && (
              <Button type="button" variant="ghost" onClick={onReset}>
                {t("settings.reset")}
              </Button>
            )}
            <Button type="submit" loading={pending} disabled={!dirty || !valid}>
              {t("common.save")}
            </Button>
          </div>
        </div>
      )}
    </form>
  );
}

function GoalsForm({
  goals: initial,
  vocab,
  write,
  pending,
  onSave,
}: {
  goals: Goal[];
  vocab: Vocab;
  write: boolean;
  pending: boolean;
  onSave: (goals: Goal[]) => void;
}) {
  const [goals, setGoals] = useState(initial);
  const set = (i: number, patch: Partial<Goal>) =>
    setGoals((list) =>
      list.map((g, j) => {
        if (j === i) return { ...g, ...patch };
        // revenue and customer each mark one goal: choosing one here clears it on the others
        return {
          ...g,
          ...(patch.revenue ? { revenue: false } : {}),
          ...(patch.customer ? { customer: false } : {}),
        };
      }),
    );
  return (
    <EditorForm
      write={write}
      pending={pending}
      dirty={JSON.stringify(goals) !== JSON.stringify(initial)}
      valid={goalsValid(goals)}
      onSave={() => onSave(goals)}
      onReset={() => setGoals(initial)}
    >
      {goals.length > 0 && (
        <ul className="flex flex-col divide-y rounded-lg border" aria-label={t("mk.spend_goals")}>
          {goals.map((g, i) => (
            // goals have no stable id while editing; their position is their identity
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <li key={i} className="flex flex-col gap-3 p-3">
              <div className="flex flex-wrap items-end gap-3">
                <TextField
                  label={t("mk.goal_name")}
                  value={g.name ?? ""}
                  placeholder={g.event || undefined}
                  className="w-48"
                  onChange={(name) => set(i, { name: name || undefined })}
                />
                {(g.kind ?? "event") === "event" ? (
                  <SuggestField
                    label={t("mk.goal_event")}
                    value={g.event ?? ""}
                    items={vocab.events}
                    icons={vocab.eventIcons}
                    className="w-56"
                    onChange={(event) => set(i, { event })}
                  />
                ) : (
                  <p className="pb-1.5 font-mono text-muted-foreground text-xs">
                    {g.kind === "table" ? g.table : g.key}
                  </p>
                )}
                {g.revenue && (g.kind ?? "event") === "event" && (
                  <SuggestField
                    label={t("mk.goal_value_property")}
                    value={g.value_property ?? ""}
                    items={vocab.props}
                    placeholder="revenue"
                    className="w-44"
                    onChange={(v) => set(i, { value_property: v || null })}
                  />
                )}
                <div className="flex items-center gap-4 pb-1.5">
                  <ToggleRow label={t("mk.goal_revenue")}>
                    <Switch
                      aria-label={t("mk.goal_revenue")}
                      checked={!!g.revenue}
                      onCheckedChange={(v) => set(i, { revenue: v })}
                    />
                  </ToggleRow>
                  <ToggleRow label={t("mk.goal_customer")}>
                    <Switch
                      aria-label={t("mk.goal_customer")}
                      checked={!!g.customer}
                      onCheckedChange={(v) => set(i, { customer: v })}
                    />
                  </ToggleRow>
                </div>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-sm"
                  className="ms-auto"
                  aria-label={t("mk.goal_remove", { n: i + 1 })}
                  onClick={() => setGoals((list) => list.filter((_, j) => j !== i))}
                >
                  <X aria-hidden />
                </Button>
              </div>
              {(g.kind ?? "event") === "event" && (
                <FilterList
                  label={t("insights.filters")}
                  filters={g.filters}
                  vocab={vocab}
                  onChange={(filters) => set(i, { filters })}
                />
              )}
            </li>
          ))}
        </ul>
      )}
      {goals.length < 10 && (
        <Button
          type="button"
          variant="outline"
          size="sm"
          className="self-start"
          onClick={() => setGoals((list) => [...list, { kind: "event", event: "" }])}
        >
          <Plus aria-hidden />
          {t("mk.goal_add")}
        </Button>
      )}
    </EditorForm>
  );
}

function TestAccountsForm({
  s,
  vocab,
  write,
  pending,
  onSave,
}: {
  s: SpendSettings;
  vocab: Vocab;
  write: boolean;
  pending: boolean;
  onSave: (c: { filter_test_accounts: boolean; test_account_filters: InsightFilter[] }) => void;
}) {
  const initial = {
    filter_test_accounts: s.filter_test_accounts,
    test_account_filters: s.test_account_filters as InsightFilter[],
  };
  const [v, setV] = useState(initial);
  return (
    <EditorForm
      write={write}
      pending={pending}
      dirty={JSON.stringify(v) !== JSON.stringify(initial)}
      valid={v.test_account_filters.every((f) => !!f.prop)}
      onSave={() => onSave(v)}
      onReset={() => setV(initial)}
    >
      <ToggleRow label={t("mk.spend_filter_tests")}>
        <Switch
          aria-label={t("mk.spend_filter_tests")}
          checked={v.filter_test_accounts}
          onCheckedChange={(filter_test_accounts) => setV({ ...v, filter_test_accounts })}
        />
      </ToggleRow>
      <FilterList
        label={t("mk.spend_test_filters")}
        filters={v.test_account_filters}
        vocab={vocab}
        onChange={(test_account_filters) => setV({ ...v, test_account_filters })}
      />
    </EditorForm>
  );
}
