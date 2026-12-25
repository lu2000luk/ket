// Known kind/type/provider values (owner item 17): one registry feeds the selects (`kindOptions`) and every place
// that shows a value (`KindLabel`: logo + cased label in list cells, detail headers, fact lists, badges), so the
// two never drift. Lives beside brand-icons and, like it, is imported only by routes (keeps the entry chunk small).
import type { ReactNode } from "react";
import { kindIcon } from "@/components/brand-icons";
import { API_TYPES, SEARCH_KINDS } from "@/lib/ai";
import { ACTION_TYPES } from "@/lib/crashes";
import { type MessageKey, t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

// proper names, not translated
const NAME: Record<string, string> = {
  postgres: "PostgreSQL",
  mysql: "MySQL",
  redis: "Redis",
  mongodb: "MongoDB",
  sqlite: "SQLite",
  clickhouse: "ClickHouse",
  duckdb: "DuckDB",
  doris: "Doris",
  http: "HTTP",
  prometheus: "Prometheus",
  loki: "Loki",
  tempo: "Tempo",
  s3: "S3",
  r2: "Cloudflare R2",
  hf_bucket: "Hugging Face bucket",
  gcs: "Google Cloud Storage",
  azure: "Azure Blob Storage",
  github: "GitHub",
  gitlab: "GitLab",
  gitea: "Gitea",
  forgejo: "Forgejo",
  bitbucket: "Bitbucket",
  bitbucket_dc: "Bitbucket Data Center",
  stripe: "Stripe",
  app_store: "App Store",
  play: "Google Play",
  ketql: "KetQL",
  string: "String",
  number: "Number",
  boolean: "Boolean",
  json: "JSON",
  ses: "Amazon SES",
  postmark: "Postmark",
  resend: "Resend",
  sendgrid: "SendGrid",
  mailgun: "Mailgun",
  smtp: "SMTP",
  webhook: "Webhook",
  slack: "Slack",
  discord: "Discord",
  hubspot: "HubSpot",
  salesforce: "Salesforce",
  intercom: "Intercom",
  twenty: "Twenty",
};
const name = (v: string) => NAME[v] ?? v;

const SETS = {
  connector: {
    values: [
      "postgres",
      "mysql",
      "redis",
      "mongodb",
      "sqlite",
      "clickhouse",
      "http",
      "prometheus",
      "loki",
      "tempo",
    ] as const,
    label: name,
  },
  export: { values: ["s3", "gcs", "azure", "http"] as const, label: name },
  backup_target: { values: ["s3", "r2", "hf_bucket"] as const, label: name },
  alert_action: { values: ACTION_TYPES, label: (v) => t(`alerts.action_${v}` as MessageKey) },
  ai_api: { values: API_TYPES, label: (v) => t(`ai.api_${v}` as MessageKey) },
  search_engine: { values: SEARCH_KINDS, label: (v) => t(`ai.engine_${v}` as MessageKey) },
  webhook_scheme: {
    values: [
      "standard_webhooks",
      "stripe",
      "github",
      "gitlab",
      "gitea",
      "slack",
      "shopify",
      "twilio",
      "jwt",
      "basic",
      "hmac",
      "bearer",
      "grafana",
      "cap",
      "none",
    ] as const,
    label: (v) => t(`webhooks.scheme.${v}` as MessageKey),
  },
  git: { values: ["github", "gitlab", "gitea"] as const, label: name },
  // a primary repository, a release or an artifact source can live on (14 §4)
  forge: {
    values: ["github", "gitlab", "bitbucket", "bitbucket_dc", "gitea", "forgejo"] as const,
    label: name,
  },
  revenue: { values: ["stripe", "app_store", "play"] as const, label: name },
  sql_dialect: { values: ["ketql", "clickhouse", "duckdb", "doris"] as const, label: name },
  var_type: { values: ["string", "number", "boolean", "json"] as const, label: name },
  messaging_provider: {
    values: [
      "ses",
      "postmark",
      "resend",
      "sendgrid",
      "mailgun",
      "smtp",
      "webhook",
      "slack",
      "discord",
    ] as const,
    label: name,
  },
  crm: { values: ["hubspot", "salesforce", "intercom", "twenty", "webhook"] as const, label: name },
} satisfies Record<string, { values: readonly string[]; label: (v: string) => string }>;

export type KindSet = keyof typeof SETS;
export type KindValue<S extends KindSet> = (typeof SETS)[S]["values"][number];

/** The display label of a value; an unknown value (a newer server) shows as is. */
export function kindLabel(set: KindSet, value: string): string {
  return (SETS[set].values as readonly string[]).includes(value) ? SETS[set].label(value) : value;
}

/** Select options (value, label, logo) of a set, in the registry's order. */
export function kindOptions<S extends KindSet>(
  set: S,
): { value: KindValue<S>; label: string; icon: ReactNode }[] {
  return SETS[set].values.map((v) => ({
    value: v as KindValue<S>,
    label: kindLabel(set, v),
    icon: kindIcon(v),
  }));
}

/** A known value as its logo plus label; inherits the text size, the icon follows it (16 in rows, 12 in badges). */
export function KindLabel({
  set,
  value,
  className,
}: {
  set: KindSet;
  /** nothing renders for a missing value */
  value: string | null | undefined;
  className?: string;
}) {
  if (!value) return null;
  return (
    <span
      data-slot="kind-label"
      className={cn(
        "inline-flex min-w-0 items-center gap-1.5 align-middle [&_svg]:size-4 [&_svg]:shrink-0",
        className,
      )}
    >
      {kindIcon(value)}
      <span className="truncate">{kindLabel(set, value)}</span>
    </span>
  );
}
