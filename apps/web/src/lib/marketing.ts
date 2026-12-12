// Marketing pages (08 "Marketing", #216): the shapes of the messaging, offers, links, referral, CRM sync and
// attribution Ops the dashboard reads, and the helpers they share (provider forms from JSON Schema, UTM targets,
// durations). Pure: tested in marketing.test.ts.
import type { FieldSpec } from "@/components/settings/kit";

export type Channel = "email" | "webhook" | "slack" | "discord" | "in_app";
export type Category = "marketing" | "transactional" | "operational";

export interface Connection {
  id: string;
  env_id: string;
  channel: Exclude<Channel, "in_app">;
  provider: string;
  name: string;
  config: Record<string, unknown>;
  secrets_set: string[];
  is_default: boolean;
  verified_at: string | null;
  callback_path: string | null;
  created_at: string;
  updated_at: string;
}

export interface JsonSchemaProp {
  type?: string;
  enum?: string[];
  description?: string;
  writeOnly?: boolean;
  format?: string;
  minimum?: number;
  maximum?: number;
  title?: string;
  default?: unknown;
}

export interface ProviderSchema {
  type?: string;
  properties?: Record<string, JsonSchemaProp>;
  required?: string[];
}

export interface Provider {
  provider: string;
  channel: string;
  label: string;
  source: "builtin" | "script";
  script?: string;
  config_schema: ProviderSchema;
  callbacks: boolean;
}

export interface TemplateVersion {
  version: number;
  commit: string | null;
  content: TemplateContent;
  compiled?: Record<string, unknown>;
  warnings: string[];
  created_at: string;
  created_by: string;
}

export interface TemplateContent {
  default_locale?: string;
  locales?: Record<string, Record<string, string>>;
}

export interface RepoPaths {
  default_locale?: string;
  locales?: Record<string, { body?: string; text?: string }>;
}

export interface Template {
  id: string;
  project_id: string;
  key: string;
  name: string;
  channel: Channel;
  category: Category;
  source: "stored" | "repo";
  topic: string | null;
  repo_paths: RepoPaths | null;
  vars_schema: Record<string, unknown>;
  current_version: number;
  version: TemplateVersion | null;
  created_at: string;
  updated_at: string;
}

export interface TemplateCaps {
  channels: string[];
  filters: string[];
  mjml: boolean;
  namespace: Record<string, string[]>;
  parts: Record<string, string[]>;
}

export interface TemplateIssue {
  locale: string | null;
  part: string | null;
  message: string;
  reason: string | null;
}

export interface Preview {
  html: string | null;
  text: string | null;
  subject: string | null;
  preheader: string | null;
  data: unknown;
  locale: string;
  version: number;
  unknown_vars: number;
  errors: TemplateIssue[];
  headers: Record<string, unknown>;
}

export interface BroadcastRun {
  run: number | null;
  /** planning | planned | empty | cancelled, or a send_broadcast run's status (lib/broadcasts RunStatus) */
  state: string;
  /** `bcr_` id of a send_broadcast run */
  run_id?: string | null;
  winner?: string | null;
  planned: number;
  chunks: number;
  started_at: string;
  planned_at: string | null;
  cancelled_at: string | null;
  version: number | null;
}

export interface Broadcast {
  id: string;
  env_id: string;
  key: string;
  name: string;
  description: string | null;
  kind: "triggered" | "broadcast";
  status: "draft" | "live" | "paused" | "archived";
  cohort: string | null;
  at: string | null;
  recurrence: string | null;
  next_run_at: string | null;
  eta_seconds: number | null;
  live_version: number | null;
  runs: number;
  run: BroadcastRun | null;
  draft: { nodes?: Record<string, Record<string, unknown>> } & Record<string, unknown>;
  draft_rev: number;
  created_at: string;
  updated_at: string;
}

export interface Estimate {
  audience: number | null;
  basis: "cohort" | "event" | "api";
  entries_per_day: number | null;
  sample: string[];
}

export type InAppKind =
  | "banner"
  | "modal"
  | "slide_in"
  | "tooltip"
  | "fullscreen"
  | "survey"
  | "custom";

export interface InAppButton {
  label: string;
  style?: string;
  action?: { type: string; url?: string; [k: string]: unknown };
}

export interface InAppSpec {
  audience?: string;
  trigger?: { event?: string; screen?: string; url?: string; flag?: string; where?: string };
  content?: {
    title?: string;
    body?: string;
    image?: string;
    buttons?: InAppButton[];
    position?: string;
    anchor?: string;
    dismissible?: boolean;
  };
  survey?: string;
  frequency?: { max_impressions?: number; per_ms?: number; dismiss_forever?: boolean };
  priority?: number;
  delay_ms?: number;
  inbox?: boolean;
  [k: string]: unknown;
}

export interface InAppMessage {
  id: string;
  env_id: string;
  key: string;
  kind: InAppKind;
  status: "draft" | "live" | "paused" | "archived";
  spec: InAppSpec;
  starts_at: string | null;
  ends_at: string | null;
  version: number;
  created_at: string;
  updated_at: string;
}

export type DeliveryStatus =
  | "queued"
  | "deferred"
  | "suppressed"
  | "sent"
  | "failed"
  | "delivered"
  | "opened"
  | "clicked"
  | "bounced"
  | "complained"
  | "unsubscribed";

export interface Delivery {
  id: string;
  env_id: string;
  user_id: string;
  channel: string;
  connection_id: string | null;
  provider: string | null;
  category: Category;
  topic: string | null;
  template_id: string | null;
  template_version: number | null;
  journey_id: string | null;
  journey_version: number | null;
  node_id: string | null;
  source: string;
  status: DeliveryStatus;
  reason: string | null;
  provider_message_id: string | null;
  attempts: number;
  sent_at: string | null;
  history: { status: string; reason: string | null; at: string }[];
  created_at: string;
  updated_at: string;
}

export interface Suppression {
  channel: string;
  address_hash: string;
  reason: "hard_bounce" | "complaint" | "unsubscribe_all" | "manual" | "invalid";
  created_at: string;
}

export type Utm = Partial<Record<(typeof UTM_KEYS)[number], string>>;

export interface TrackedLink {
  id: string;
  env_id: string;
  slug: string;
  url: string;
  name: string | null;
  destination_url: string;
  target: string;
  utm: Utm;
  expires_at: string | null;
  archived_at: string | null;
  /** false: every visit counts (the env's click filters are skipped) */
  click_filters?: boolean;
  created_by: string;
  inserted_at: string;
  updated_at: string;
}

export interface LinkStats {
  link: string;
  slug: string;
  clicks: number;
  visitors: number;
  /** visits the click filters dropped */
  filtered?: number;
  by_day: { day: string; clicks: number; filtered?: number }[];
}

export interface Program {
  id: string;
  env_id: string;
  key: string;
  name: string;
  status: "active" | "paused";
  conversion_event: string;
  destination_url: string;
  rules: {
    block_same_device?: boolean;
    max_rewards_per_referrer?: number | null;
    window_days?: number;
  };
  checked_until: string | null;
  inserted_at: string;
  updated_at: string;
}

export interface ProgramStats {
  program: string;
  program_id: string;
  codes: number;
  clicks: number | null;
  conversions: number;
  conversion_rate: number | null;
  blocked: Record<string, number>;
  top_referrers: { user_id: string; conversions: number }[];
}

export type OfferKind = "percent_off" | "amount_off_micros" | "trial_days" | "custom";

export interface Offer {
  id: string;
  project_id: string;
  key: string;
  name: string;
  kind: OfferKind;
  description: string | null;
  client_visible: boolean;
  archived: boolean;
  constraints: {
    min?: number;
    max?: number;
    default_ttl_ms?: number;
    max_active_per_user?: number;
    eligible?: string;
  };
  inserted_at: string;
  updated_at: string;
}

export interface Grant {
  key: string;
  offer_id: string | null;
  value: unknown;
  source: string;
  granted_at: number;
  expires_at: number | null;
  redeemed_at: number | null;
  order_id: string | null;
}

export interface OfferStatRow {
  offer: string;
  source: string;
  granted: number;
  redeemed: number;
  redeem_rate: number | null;
}

export type CrmKind = "webhook" | "hubspot" | "salesforce" | "intercom" | "twenty";

export interface SyncDestination {
  id: string;
  env_id: string;
  kind: CrmKind;
  name: string;
  config: Record<string, unknown>;
  secret_keys: string[];
  signing_secret?: string | null;
  verified_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface SyncResult {
  added?: number;
  updated?: number;
  removed?: number;
  skipped?: number;
  failed?: number;
  errors?: { user_id?: string; message?: string; [k: string]: unknown }[];
}

export type Schedule = "every_15m" | "every_1h" | "every_6h" | "daily" | "manual";

export interface AudienceSync {
  id: string;
  env_id: string;
  kind: "crm" | "ad_audience";
  cohort_id: string;
  destination_id: string;
  destination_ref: string | null;
  membership: { mode: "property" | "list" | "tag"; name: string };
  match_on: "email" | "app_user_id";
  on_exit: "unset" | "delete" | "keep";
  properties: { from: string; to: string }[];
  schedule: Schedule;
  status: "active" | "paused" | "failing";
  failure_streak: number;
  last_result: SyncResult | null;
  last_synced_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface SyncPreview {
  adds: number;
  updates: number;
  removes: number;
  skipped: number;
  dsr_pending: number;
  samples: {
    action: string;
    user_id: string;
    match: string | null;
    props: Record<string, unknown>;
  }[];
}

export interface Topic {
  id: string;
  project_id: string;
  key: string;
  name: string;
  channels: Channel[];
  default_status: "opted_in" | "opted_out";
  created_at: string;
  updated_at: string;
}

export interface Cap {
  channel: string;
  category: Category;
  max: number;
  per_ms?: number;
  window?: "minute" | "hour" | "day" | "week" | "month" | "year";
}

export interface MessagingSettings {
  env_id: string;
  caps: Cap[];
  on_cap: "drop" | "defer";
  opt_in_everywhere: boolean;
  postal_address: string | null;
  quiet_hours: {
    from?: string;
    to?: string;
    channels?: string[];
    fallback_tz?: string | null;
  } | null;
  /** branding of the hosted preference and unsubscribe pages (#216) */
  preference_center?: { logo_url?: string | null; accent_color?: string | null } | null;
}

// --- constants ----------------------------------------------------------------------------------------------------

export const CHANNELS: Channel[] = ["email", "webhook", "slack", "discord", "in_app"];
export const CATEGORIES: Category[] = ["marketing", "transactional", "operational"];
export const UTM_KEYS = ["source", "medium", "campaign", "term", "content", "id"] as const;
export const CRM_KINDS: CrmKind[] = ["hubspot", "salesforce", "intercom", "twenty", "webhook"];
export const SCHEDULES: Schedule[] = ["every_15m", "every_1h", "every_6h", "daily", "manual"];
export const IN_APP_KINDS: InAppKind[] = [
  "banner",
  "modal",
  "slide_in",
  "tooltip",
  "fullscreen",
  "survey",
  "custom",
];
export const DELIVERY_STATUSES: DeliveryStatus[] = [
  "queued",
  "deferred",
  "suppressed",
  "sent",
  "failed",
  "delivered",
  "opened",
  "clicked",
  "bounced",
  "complained",
  "unsubscribed",
];
export const SOURCES = ["api", "script", "agent", "journey", "broadcast", "test"] as const;

/** The membership modes each CRM supports (the destination modules' `modes/0`). */
export const CRM_MODES: Record<CrmKind, AudienceSync["membership"]["mode"][]> = {
  webhook: ["property", "list", "tag"],
  hubspot: ["property", "list"],
  salesforce: ["property", "list"],
  intercom: ["property", "tag"],
  twenty: ["property"],
};

/** The config and secret fields of each CRM destination kind (the server validates the same set). */
export const CRM_FIELDS: Record<CrmKind, { name: string; secret?: boolean; required?: boolean }[]> =
  {
    hubspot: [{ name: "token", secret: true, required: true }, { name: "id_property" }],
    salesforce: [
      { name: "base_url", required: true },
      { name: "client_id", secret: true, required: true },
      { name: "client_secret", secret: true },
      { name: "refresh_token", secret: true },
      { name: "object" },
      { name: "external_id_field" },
      { name: "login_url" },
      { name: "api_version" },
    ],
    intercom: [{ name: "token", secret: true, required: true }, { name: "api_version" }],
    twenty: [{ name: "token", secret: true, required: true }, { name: "base_url" }],
    webhook: [
      { name: "url", required: true },
      { name: "signing_secret", secret: true },
    ],
  };

// --- helpers -------------------------------------------------------------------------------------------------------

/** A JSON Schema property's field in the settings form: secrets, numbers, switches, selects, text. */
export function fieldOf(
  name: string,
  p: JsonSchemaProp,
  required: boolean,
  label: (name: string) => string,
): FieldSpec {
  const base = {
    name,
    label: p.title ?? label(name),
    required,
    help: p.description && p.description !== name ? sentence(p.description) : undefined,
    // tuning numbers and overrides most people leave alone
    optional:
      !required && (name === "rate_per_s" || /base_url|host|login_url|api_version/.test(name)),
  };
  if (p.writeOnly) return { ...base, kind: "secret" };
  if (p.enum)
    return { ...base, kind: "select", options: p.enum.map((v) => ({ value: v, label: v })) };
  if (p.type === "boolean") return { ...base, kind: "bool" };
  if (p.type === "integer" || p.type === "number")
    return { ...base, kind: "number", min: p.minimum, max: p.maximum, nullable: !required };
  return { ...base, kind: "text", wide: /url|address/.test(name) };
}

/** The form fields of a provider's config schema, required ones first, `ket-secret` fields left to a picker. */
export function providerFields(
  schema: ProviderSchema,
  label: (name: string) => string,
): FieldSpec[] {
  const req = new Set(schema.required ?? []);
  return Object.entries(schema.properties ?? {})
    .filter(([, p]) => p.format !== "ket-secret")
    .sort(([a], [b]) => Number(req.has(b)) - Number(req.has(a)))
    .map(([name, p]) => fieldOf(name, p, req.has(name), label));
}

/** The `ket-secret` fields of a script provider: each names a project secret. */
export const secretRefFields = (schema: ProviderSchema) =>
  Object.entries(schema.properties ?? {})
    .filter(([, p]) => p.format === "ket-secret")
    .map(([name, p]) => ({ name, required: (schema.required ?? []).includes(name), prop: p }));

/** Splits a form's changes into `config` and write-only `secrets` by the provider's schema. */
export function splitSecrets(
  schema: ProviderSchema,
  changes: Record<string, unknown>,
): { config: Record<string, unknown>; secrets: Record<string, unknown> } {
  const config: Record<string, unknown> = {};
  const secrets: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(changes))
    (schema.properties?.[k]?.writeOnly ? secrets : config)[k] = v;
  return { config, secrets };
}

/** The destination with its UTM parameters, as the link redirects (empty values left out, existing query kept). */
export function utmTarget(destination: string, utm: Utm): string {
  const pairs = UTM_KEYS.flatMap((k) => {
    const v = utm[k]?.trim();
    return v ? [`utm_${k}=${encodeURIComponent(v)}`] : [];
  });
  if (pairs.length === 0) return destination;
  const [base, hash] = destination.split("#", 2);
  const sep = base.includes("?") ? (base.endsWith("?") || base.endsWith("&") ? "" : "&") : "?";
  return `${base}${sep}${pairs.join("&")}${hash !== undefined ? `#${hash}` : ""}`;
}

const MS = { d: 86_400_000, h: 3_600_000, m: 60_000, s: 1_000 } as const;

/** `604800000` → "7d", `5400000` → "1h 30m"; null for nothing. */
export function formatMs(ms: number | null | undefined): string | null {
  if (ms == null || !Number.isFinite(ms) || ms <= 0) return null;
  const out: string[] = [];
  let rest = Math.round(ms);
  for (const [u, n] of Object.entries(MS)) {
    const q = Math.floor(rest / n);
    if (q > 0) out.push(`${q}${u}`);
    rest -= q * n;
    if (out.length === 2) break;
  }
  return out.join(" ") || `${ms}ms`;
}

/** "7d", "12h", "30m", "1d 12h" → ms; null when it does not parse. */
export function parseDuration(s: string): number | null {
  const parts = s.trim().toLowerCase().split(/\s+/).filter(Boolean);
  if (parts.length === 0) return null;
  let total = 0;
  for (const p of parts) {
    const m = /^(\d+(?:\.\d+)?)([dhms])$/.exec(p);
    if (!m) return null;
    total += Number(m[1]) * MS[m[2] as keyof typeof MS];
  }
  return Math.round(total);
}

/** An offer value for people: 20 % off, $5.00 off, 14 trial days. */
export function offerValue(kind: OfferKind, v: unknown, currency = "USD"): string {
  if (typeof v !== "number") return v == null ? "—" : JSON.stringify(v);
  if (kind === "percent_off") return `${v}%`;
  if (kind === "amount_off_micros")
    return new Intl.NumberFormat("en", { style: "currency", currency }).format(v / 1_000_000);
  if (kind === "trial_days") return `${v}d`;
  return String(v);
}

/** The key a name derives (`Welcome email` → `welcome-email`), within the server's key pattern. */
export const keyOf = (name: string) =>
  name
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 64);

export const KEY_RE = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

/** A delivery's tone: delivered/opened/clicked good, suppressed/deferred neutral or waiting, failures bad. */
export function deliveryTone(s: string): "success" | "warning" | "error" | "info" | "neutral" {
  if (["delivered", "opened", "clicked"].includes(s)) return "success";
  if (["failed", "bounced", "complained"].includes(s)) return "error";
  if (["deferred", "unsubscribed"].includes(s)) return "warning";
  if (s === "sent" || s === "queued") return "info";
  return "neutral";
}

/** A first-letter-capital sentence without a trailing period (schema descriptions are lowercase phrases). */
export const sentence = (s: string) => s.charAt(0).toUpperCase() + s.slice(1).replace(/\.$/, "");

/** The editable parts of a template channel, in editor order (`templates.capabilities` parts). */
export function partsOf(
  caps: TemplateCaps | undefined,
  channel: Channel,
  mjml: boolean,
  body?: EmailBody,
): string[] {
  const parts =
    caps?.parts[channel] ??
    (channel === "email" ? ["subject", "preheader", "mjml", "html", "tsx", "text"] : ["json"]);
  // an email body is one of MJML, HTML or React (tsx); MJML before HTML when the server can compile it
  if (channel !== "email") return parts;
  const b = body ?? (mjml ? "mjml" : "html");
  const out = parts.filter((p) => !EMAIL_BODIES.includes(p as EmailBody) || p === b);
  return out.includes(b) ? out : [...out.filter((p) => p !== "text"), b, "text"];
}

export type EmailBody = "mjml" | "html" | "tsx";
export const EMAIL_BODIES: EmailBody[] = ["mjml", "html", "tsx"];

/** The body format of one locale's email content: React when it has `tsx`, else MJML or HTML. */
export function bodyFormat(values: Record<string, string>, mjml: boolean): EmailBody {
  if (values.tsx !== undefined) return "tsx";
  if (values.html !== undefined && values.mjml === undefined) return "html";
  return mjml ? "mjml" : "html";
}

/**
 * The locale's parts with its body switched to `to`, keeping the other parts. The body comes back from `kept` (bodies
 * switched away from earlier, so MJML → React → MJML loses nothing); a new React body starts from the starter.
 */
export function switchBody(
  values: Record<string, string>,
  to: EmailBody,
  kept: Record<string, string> = {},
): Record<string, string> {
  const rest = Object.fromEntries(
    Object.entries(values).filter(([k]) => !EMAIL_BODIES.includes(k as EmailBody)),
  );
  return { ...rest, [to]: values[to] ?? kept[to] ?? (to === "tsx" ? REACT_EMAIL_STARTER : "") };
}

/** The email bodies of a locale's parts (what switching away from a body keeps aside). */
export function bodiesOf(values: Record<string, string>): Record<string, string> {
  return Object.fromEntries(
    Object.entries(values).filter(([k]) => EMAIL_BODIES.includes(k as EmailBody)),
  );
}

/** The render mode a React email's front matter asks for (`render: per_message`), static by default. */
export function renderMode(tsx: string | undefined): "static" | "per_message" {
  const fm = /^---\r?\n([\s\S]*?)\r?\n---\r?\n/.exec(tsx ?? "");
  return fm && /^render:\s*["']?per_message["']?\s*$/m.test(fm[1]) ? "per_message" : "static";
}

export const REACT_EMAIL_STARTER = `---
render: static
---
import { Body, Button, Container, Heading, Html, Text } from "react-email";
import { If, V, v } from "@ket/ui-kit/email";

export default function Email() {
  return (
    <Html>
      <Body style={{ fontFamily: "system-ui, sans-serif", color: "#18181b" }}>
        <Container style={{ maxWidth: 560, padding: 24 }}>
          <Heading>
            Welcome, <V path="user.props.firstName" fallback="there" />
          </Heading>
          <If when="user.props.plan == 'pro'" else={<Text>Upgrade any time from your settings.</Text>}>
            <Text>Thanks for being on Pro.</Text>
          </If>
          <Button href={v("ket.preferences_url")}>Email preferences</Button>
        </Container>
      </Body>
    </Html>
  );
}
`;

/** `templates.validate`: the save-time checks and, when valid, the compiled parts per locale (the HTML output). */
export interface TemplateValidation {
  valid: boolean;
  errors: TemplateIssue[];
  warnings: string[];
  compiled?: {
    default_locale?: string;
    locales?: Record<string, Record<string, string>>;
  } | null;
}

/** Liquid completions of the template namespace: `user.props`, `ket.unsubscribe_url`, … */
export function namespaceCompletions(ns: Record<string, string[]> | undefined) {
  return Object.entries(ns ?? {}).flatMap(([root, keys]) => [
    { label: root, detail: "variable" },
    ...keys.map((k) => ({ label: `${root}.${k}`, detail: root })),
  ]);
}

/**
 * Wraps an HTML email body in a document for the sandboxed preview iframe. Mail clients show a message on its own
 * white page whatever the dashboard theme, so the preview does too.
 */
export function previewDoc(html: string | null): string {
  const body = html ?? "";
  if (/<html[\s>]/i.test(body)) return body;
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><style>body{margin:0;padding:24px;font:14px/1.5 system-ui,sans-serif;background:#fff;color:#1c1917}img{max-width:100%}</style></head><body>${body}</body></html>`;
}

/** The badge tone of a draft/live/paused/archived status (broadcasts, in-app messages). */
export const STATUS_TONE = {
  draft: "neutral",
  live: "success",
  paused: "warning",
  archived: "neutral",
} as const;

export const OFFER_KINDS: OfferKind[] = [
  "percent_off",
  "amount_off_micros",
  "trial_days",
  "custom",
];
