// `/compliance/consent` (08 §2.5, E): consent mode, enforcement and per-region overrides
// (consent_configs.get / consent_configs.update), the effective region map, the banner snippet (@ket/sdk-js) and the
// consent proof ledger (consent_records.list; ids masked without pii:read, which the user filter also needs).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { MaybeMasked } from "@/components/compliance/parts";
import { LoadMore } from "@/components/data/parts";
import {
  CodeBlock,
  JsonView,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
  when,
} from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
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
    <SettingsPage title={t("nav.consent")} description={t("settings.consent_body")}>
      <Loaded q={q}>
        {(c) => (
          <>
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
          </>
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
  const rows = q.data?.pages.flatMap((p) => p.records ?? []) ?? [];

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const v = (k: string) => String(f.get(k) ?? "").trim() || undefined;
    setFilters({ source: v("source"), region: v("region"), user: pii ? v("user") : undefined });
  }

  return (
    <Section title={t("consent.records")} description={t("consent.records_body")}>
      <form
        aria-label={t("consent.records_filters")}
        className="mb-4 flex flex-wrap items-end gap-3"
        onSubmit={submit}
      >
        <Field className="w-36">
          <FieldLabel>{t("consent.source")}</FieldLabel>
          <Input name="source" maxLength={64} placeholder="banner" />
        </Field>
        <Field className="w-28">
          <FieldLabel>{t("consent.region")}</FieldLabel>
          <Input name="region" maxLength={16} placeholder="DE" />
        </Field>
        {pii && (
          <Field className="w-56">
            <FieldLabel>{t("consent.user")}</FieldLabel>
            <Input name="user" maxLength={200} autoComplete="off" />
          </Field>
        )}
        <Button type="submit" variant="outline">
          {t("compliance.apply")}
        </Button>
      </form>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("consent.records_empty")}</p>
      ) : (
        <>
          <Table aria-label={t("consent.records")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("compliance.time")}</TableHead>
                <TableHead>{t("consent.user")}</TableHead>
                <TableHead>{t("consent.granted")}</TableHead>
                <TableHead>{t("consent.source")}</TableHead>
                <TableHead>{t("consent.region")}</TableHead>
                <TableHead>{t("consent.versions")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {rows.map((r) => (
                <TableRow key={r.id}>
                  <TableCell className="whitespace-nowrap tabular-nums">{when(r.ts)}</TableCell>
                  <TableCell>
                    <MaybeMasked value={r.app_user_id ?? r.anonymous_id ?? r.distinct_id} />
                  </TableCell>
                  <TableCell>
                    <div className="flex flex-wrap gap-1">
                      {(r.granted ?? []).length === 0 ? (
                        <span className="text-muted-foreground text-xs">{t("consent.none")}</span>
                      ) : (
                        (r.granted ?? []).map((g) => (
                          <Badge key={g} variant="outline">
                            {g}
                          </Badge>
                        ))
                      )}
                      {r.gpc && <Badge variant="info">GPC</Badge>}
                    </div>
                  </TableCell>
                  <TableCell>{r.source ?? "—"}</TableCell>
                  <TableCell>
                    {r.region ?? "—"}
                    {r.mode && (
                      <span className="block text-muted-foreground text-xs">{r.mode}</span>
                    )}
                  </TableCell>
                  <TableCell className="font-mono text-xs">
                    {[r.policy_version, r.banner_version].filter(Boolean).join(" / ") || "—"}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
          <p className="mt-2 text-muted-foreground text-xs" aria-live="polite">
            {t("compliance.loaded", { n: formatNumber(rows.length) })}
          </p>
          <LoadMore q={q} />
        </>
      )}
    </Section>
  );
}
