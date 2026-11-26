// `/settings/ingest` (08 §2.5, E): how the edge treats this environment's events (ingest.get_settings /
// ingest.update_settings) and the recent ingest warnings (ingest.list_warnings).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Loaded, OpSettings, Section, SettingsPage, when } from "@/components/settings/kit";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/ingest")({
  component: IngestSettings,
});

function IngestSettings() {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["IngestSettings"]>("ingest.get_settings", { env_id: env.id });
  const w = useOpQuery<Schemas["IngestListWarningsOutput"]>(
    "ingest.list_warnings",
    { env_id: env.id, limit: 100 },
    { staleTime: 0 },
  );
  return (
    <SettingsPage
      title={t("nav.ingest")}
      agentChange={{ type: "ingest", op: "ingest.update_settings" }}
    >
      <Section title={t("settings.ingest_rules")}>
        <Loaded q={q}>
          {(s) => (
            <OpSettings
              value={s}
              update="ingest.update_settings"
              input={{ env_id: env.id }}
              canWrite={can(project, "events:write")}
              fields={[
                {
                  name: "store_ip",
                  label: t("settings.store_ip"),
                  kind: "select",
                  options: [
                    { value: "none", label: t("settings.ip_none") },
                    { value: "truncated", label: t("settings.ip_truncated") },
                    { value: "full", label: t("settings.ip_full") },
                  ],
                },
                {
                  name: "bot_policy",
                  label: t("settings.bot_policy"),
                  kind: "select",
                  options: [
                    { value: "tag", label: t("settings.bot_tag") },
                    { value: "drop", label: t("settings.bot_drop") },
                  ],
                },
                {
                  name: "strict_schema",
                  label: t("settings.strict_schema"),
                  kind: "bool",
                  help: t("settings.strict_schema_help"),
                },
                {
                  name: "blocked_events",
                  label: t("settings.blocked_events"),
                  kind: "lines",
                  help: t("settings.lines_help"),
                },
                {
                  name: "event_allowlist",
                  label: t("settings.event_allowlist"),
                  kind: "lines",
                  help: t("settings.allowlist_help"),
                },
                {
                  name: "property_allowlist",
                  label: t("settings.property_allowlist"),
                  kind: "lines",
                  help: t("settings.allowlist_help"),
                },
                {
                  name: "pii_props",
                  label: t("settings.pii_props"),
                  kind: "json",
                  help: t("settings.pii_props_help"),
                },
                {
                  name: "key_settings",
                  label: t("settings.key_settings"),
                  kind: "json",
                  help: t("settings.key_settings_help"),
                },
              ]}
            />
          )}
        </Loaded>
      </Section>
      <Section
        title={t("settings.ingest_warnings")}
        description={t("settings.ingest_warnings_body")}
      >
        <Loaded q={w}>
          {(d) =>
            d.warnings.length === 0 ? (
              <p className="text-muted-foreground text-sm">{t("settings.no_warnings")}</p>
            ) : (
              <Table aria-label={t("settings.ingest_warnings")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("settings.code")}</TableHead>
                    <TableHead>{t("settings.event")}</TableHead>
                    <TableHead>{t("settings.count")}</TableHead>
                    <TableHead>{t("settings.last_seen")}</TableHead>
                    <TableHead>{t("settings.sample")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {d.warnings.map((x) => (
                    <TableRow key={`${x.code}-${x.event}`}>
                      <TableCell className="font-mono">{x.code}</TableCell>
                      <TableCell className="font-mono">{x.event ?? "—"}</TableCell>
                      <TableCell className="tabular-nums">{formatNumber(x.count ?? 0)}</TableCell>
                      <TableCell>{when(x.last_seen)}</TableCell>
                      <TableCell className="max-w-72 truncate" title={x.sample ?? ""}>
                        {x.sample ?? "—"}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )
          }
        </Loaded>
      </Section>
    </SettingsPage>
  );
}
