// Ad spend settings (22 §10.7, R-41b, #423): utm_source aliases per platform, the report's default goals and KPI
// strip, the mapping coverage target and the test-account filter.
import { createFileRoute } from "@tanstack/react-router";
import {
  kpiOptions,
  platformName,
  type SpendSettings,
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
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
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
    <SettingsPage title={t("mk.ad_spend")} tabs={spendTabs(base)}>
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
      name: "goals",
      label: t("mk.spend_goals"),
      kind: "json",
      help: t("mk.spend_goals_help"),
      wide: true,
    },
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
  const testFields: FieldSpec[] = [
    { name: "filter_test_accounts", label: t("mk.spend_filter_tests"), kind: "bool" },
    {
      name: "test_account_filters",
      label: t("mk.spend_test_filters"),
      kind: "json",
      help: t("mk.spend_test_filters_help"),
      wide: true,
    },
  ];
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
      <Section title={t("mk.spend_report_defaults")} variant="flush">
        <SettingsForm
          key={JSON.stringify([s.goals, s.kpis, s.match_coverage_target])}
          disabled={!write}
          pending={save.isPending}
          value={s as unknown as Record<string, unknown>}
          fields={reportFields}
          onSave={(c) => save.mutate({ env_id: env.id, ...c })}
        />
      </Section>
      <Section title={t("mk.test_accounts")} variant="flush">
        <SettingsForm
          key={JSON.stringify([s.filter_test_accounts, s.test_account_filters])}
          disabled={!write}
          pending={save.isPending}
          value={s as unknown as Record<string, unknown>}
          fields={testFields}
          onSave={(c) => save.mutate({ env_id: env.id, ...c })}
        />
      </Section>
    </>
  );
}
