// `/compliance/consent` (08 §2.5, E): consent mode, enforcement and per-region overrides
// (consent_configs.get / consent_configs.update), the effective region map, the banner snippet (@ket/sdk-js) and the
// consent proof ledger (consent_records.list; ids masked without pii:read, which the user filter also needs).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { MaybeMasked } from "@/components/compliance/parts";
import { LoadMore } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import {
  Ago,
  CodeBlock,
  JsonView,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
} from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/consent")({
  component: Consent,
});

// code, not UI text: the SDK's consent calls (packages/sdk-js `optIn` / `optOut`)
const SNIPPET = [
  'const ket = init("ket_pk_…", { consent: "pending" });',
  "acceptButton.onclick = () => ket.optIn();",
  "declineButton.onclick = () => ket.optOut();",
].join("\n");

const opts = (values: string[]) => values.map((v) => ({ value: v, label: v }));

function Consent() {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ConsentConfig"]>("consent_configs.get", { env_id: env.id });
  return (
    <SettingsPage wide title={t("nav.consent")} description={t("settings.consent_body")}>
      <Loaded q={q}>
        {(c) => (
          <div className="grid grid-cols-1 items-start gap-8 xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]">
            <Section title={t("settings.consent_config")}>
              <OpSettings
                value={c}
                update="consent_configs.update"
                input={{ env_id: env.id }}
                canWrite={can(project, "compliance:admin")}
                fields={[
                  {
                    name: "mode",
                    label: t("settings.consent_mode"),
                    kind: "select",
                    help: t("settings.consent_mode_help"),
                    options: opts(["auto", "opt_in", "opt_out", "cookieless"]),
                  },
                  {
                    name: "enforcement",
                    label: t("settings.enforcement"),
                    kind: "select",
                    help: t("settings.enforcement_help"),
                    options: opts(["strict", "trust_sdk"]),
                  },
                  {
                    name: "region_overrides",
                    label: t("settings.region_overrides"),
                    kind: "json",
                    help: t("settings.region_overrides_help"),
                  },
                ]}
              />
            </Section>
            <Section title={t("settings.region_map")} description={t("settings.region_map_body")}>
              <JsonView label={t("settings.region_map")} value={c.region_map ?? {}} />
            </Section>
          </div>
        )}
      </Loaded>
      <Section title={t("settings.banner_snippet")} description={t("settings.banner_snippet_body")}>
        <CodeBlock label={t("settings.banner_snippet")} text={SNIPPET} />
      </Section>
      <Records />
    </SettingsPage>
  );
}

interface RecordFilters {
  source?: string;
  region?: string;
  user?: string;
}

function Records() {
  const { project, env } = Route.useRouteContext();
  const pii = can(project, "pii:read");
  const [filters, setFilters] = useState<RecordFilters>({});
  const q = useOpPages<Schemas["ConsentRecordsListOutput"]>("consent_records.list", {
    env_id: env.id,
    ...filters,
    limit: 50,
  });
  const rows = q.data?.pages.flatMap((p) => p.records ?? []);
  type Rec = NonNullable<Schemas["ConsentRecordsListOutput"]["records"]>[number];

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const v = (k: string) => String(f.get(k) ?? "").trim() || undefined;
    setFilters({ source: v("source"), region: v("region"), user: pii ? v("user") : undefined });
  }

  const columns: Column<Rec>[] = [
    {
      id: "user",
      header: t("consent.user"),
      cell: (r) => <MaybeMasked value={r.app_user_id ?? r.anonymous_id ?? r.distinct_id} />,
    },
    {
      id: "granted",
      header: t("consent.granted"),
      className: "max-w-80",
      cell: (r) => (
        <span className="flex flex-wrap gap-1">
          {(r.granted ?? []).length === 0 ? (
            <span className="text-muted-foreground">{t("consent.none")}</span>
          ) : (
            (r.granted ?? []).map((g) => (
              <Badge key={g} variant="outline">
                {g}
              </Badge>
            ))
          )}
          {r.gpc && <StatusBadge tone="info" label="GPC" />}
        </span>
      ),
    },
    { id: "source", header: t("consent.source"), cell: (r) => r.source ?? "—" },
    {
      id: "region",
      header: t("consent.region"),
      cell: (r) => (
        <span className="flex flex-col">
          <span>{r.region ?? "—"}</span>
          {r.mode && <span className="text-meta text-muted-foreground">{r.mode}</span>}
        </span>
      ),
    },
    {
      id: "versions",
      header: t("consent.versions"),
      cell: (r) => (
        <span className="font-mono text-mono">
          {[r.policy_version, r.banner_version].filter(Boolean).join(" / ") || "—"}
        </span>
      ),
    },
    { id: "at", header: t("compliance.time"), numeric: true, cell: (r) => <Ago at={r.ts} /> },
  ];

  return (
    <Section variant="bare" title={t("consent.records")} description={t("consent.records_body")}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="consent-records"
          label={t("consent.records")}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(r) => r.id ?? ""}
          maxHeight="36rem"
          toolbar={
            <form
              aria-label={t("consent.records_filters")}
              className="flex flex-wrap items-center gap-2"
              onSubmit={submit}
            >
              <Input
                name="source"
                size="sm"
                maxLength={64}
                className="w-32"
                aria-label={t("consent.source")}
                placeholder={t("consent.source")}
              />
              <Input
                name="region"
                size="sm"
                maxLength={16}
                className="w-24"
                aria-label={t("consent.region")}
                placeholder={t("consent.region")}
              />
              {pii && (
                <Input
                  name="user"
                  size="sm"
                  maxLength={200}
                  autoComplete="off"
                  className="w-48"
                  aria-label={t("consent.user")}
                  placeholder={t("consent.user")}
                />
              )}
              <Button type="submit" size="sm" variant="outline">
                {t("compliance.apply")}
              </Button>
            </form>
          }
          empty={<EmptyState title={t("consent.records_empty")} />}
          footer={
            rows &&
            rows.length > 0 && (
              <div className="flex items-center justify-between gap-3">
                <p className="text-meta text-muted-foreground tabular-nums" aria-live="polite">
                  {t("compliance.loaded", { n: formatNumber(rows.length) })}
                </p>
                <LoadMore q={q} />
              </div>
            )
          }
        />
      )}
    </Section>
  );
}
