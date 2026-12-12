// Screenshot fixtures of the marketing pages (08 "Marketing", #216): channels (built-in and script providers),
// templates and the editor with its live preview (stored and repo), broadcasts, in-app messages and the SDK-rendered
// preview, deliveries and suppressions, links and referral programs, CRM syncs and destinations, preferences, offers
// and the attribution reports. Realistic mocked Op outputs relative to now, with long names mixed in.
import type { Shot } from "./shots.manifest";

const ago = (min: number) => new Date(Date.now() - min * 60_000).toISOString();
const ahead = (min: number) => new Date(Date.now() + min * 60_000).toISOString();
const W = [1280, 768];
const P = "/acme/app/production";
const ENV = "env_production";

// --- channels -------------------------------------------------------------------------------------------------------

const PROVIDERS = [
  ...["ses", "postmark", "resend", "sendgrid", "mailgun", "smtp"].map((p) => ({
    provider: p,
    channel: "email",
    label: {
      ses: "Amazon SES",
      postmark: "Postmark",
      resend: "Resend",
      sendgrid: "SendGrid",
      mailgun: "Mailgun",
      smtp: "SMTP",
    }[p],
    source: "builtin",
    callbacks: p !== "smtp",
    config_schema: {
      type: "object",
      required: ["from", ...(p === "smtp" ? ["host"] : [])],
      properties: {
        from: { type: "string", description: "sender address" },
        reply_to: { type: "string" },
        ...(p === "smtp"
          ? {
              host: { type: "string" },
              port: { type: "integer" },
              username: { type: "string" },
              password: { type: "string", writeOnly: true },
            }
          : { api_key: { type: "string", writeOnly: true } }),
        ...(p === "ses"
          ? { region: { type: "string", enum: ["eu-west-1", "us-east-1", "us-west-2"] } }
          : {}),
        ...(p === "postmark" ? { message_stream: { type: "string" } } : {}),
      },
    },
  })),
  {
    provider: "script:brevo-mailer",
    channel: "email",
    label: "Brevo",
    source: "script",
    script: "brevo-mailer",
    callbacks: false,
    config_schema: {
      type: "object",
      required: ["from", "api_key_secret"],
      properties: {
        from: { type: "string", description: "sender address" },
        api_key_secret: {
          type: "string",
          format: "ket-secret",
          title: "API key secret",
          description: "the project secret holding the Brevo key",
        },
        sandbox: { type: "boolean", description: "accept messages without delivering them" },
      },
    },
  },
  {
    provider: "webhook",
    channel: "webhook",
    label: "Webhook",
    source: "builtin",
    callbacks: false,
    config_schema: {
      type: "object",
      required: ["endpoint_id"],
      properties: { endpoint_id: { type: "string" } },
    },
  },
  {
    provider: "slack",
    channel: "slack",
    label: "Slack",
    source: "builtin",
    callbacks: false,
    config_schema: {
      type: "object",
      required: ["webhook_url"],
      properties: { webhook_url: { type: "string", writeOnly: true } },
    },
  },
  {
    provider: "discord",
    channel: "discord",
    label: "Discord",
    source: "builtin",
    callbacks: false,
    config_schema: {
      type: "object",
      required: ["webhook_url"],
      properties: { webhook_url: { type: "string", writeOnly: true } },
    },
  },
];

const conn = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  secrets_set: [],
  is_default: false,
  verified_at: null,
  callback_path: null,
  created_at: ago(60 * 24 * 40),
  updated_at: ago(60 * 24 * 3),
  config: {},
  ...o,
});

const CONNECTIONS = [
  conn({
    id: "chn_pm",
    channel: "email",
    provider: "postmark",
    name: "Postmark (transactional)",
    config: { from: "Acme <hello@acme.dev>", message_stream: "outbound" },
    secrets_set: ["api_key"],
    is_default: true,
    verified_at: ago(90),
    callback_path: "/api/v1/messaging/callbacks/chn_pm",
  }),
  conn({
    id: "chn_ses",
    channel: "email",
    provider: "ses",
    name: "SES marketing (eu-west-1)",
    config: { from: "Acme news <news@mail.acme.dev>", region: "eu-west-1" },
    secrets_set: ["api_key"],
    verified_at: ago(60 * 24),
    callback_path: "/api/v1/messaging/callbacks/chn_ses",
  }),
  conn({
    id: "chn_brevo",
    channel: "email",
    provider: "script:brevo-mailer",
    name: "Brevo via script",
    config: { from: "team@acme.dev", api_key_secret: "BREVO_KEY", sandbox: true },
  }),
  conn({
    id: "chn_slack",
    channel: "slack",
    provider: "slack",
    name: "#growth-alerts-and-very-long-channel-name-for-weekly-digests",
    secrets_set: ["webhook_url"],
    verified_at: ago(60 * 5),
  }),
  conn({
    id: "chn_wh",
    channel: "webhook",
    provider: "webhook",
    name: "CRM bridge",
    config: { endpoint_id: "whe_1" },
  }),
];

const channelOps = {
  "channels.providers": { providers: PROVIDERS },
  "channels.list": { connections: CONNECTIONS, next: null },
  "webhooks.list": {
    endpoints: [{ id: "whe_1", url: "https://hooks.acme.dev/ket", description: "CRM bridge" }],
    next: null,
  },
  "secrets.list": { secrets: [{ name: "BREVO_KEY" }, { name: "STRIPE_KEY" }], next: null },
};

// --- templates ------------------------------------------------------------------------------------------------------

const MJML = `<mjml>
  <mj-body background-color="#f4f4f5">
    <mj-section>
      <mj-column>
        <mj-text font-size="20px">Welcome, {{ user.props.first_name }}!</mj-text>
        <mj-text>Your workspace is ready. Invite your team to get the most out of it.</mj-text>
        <mj-button href="{{ vars.cta_url | track_link }}">Open your dashboard</mj-button>
        <mj-text font-size="12px">{{ ket.postal_address }} · <a href="{{ ket.unsubscribe_url }}">Unsubscribe</a></mj-text>
      </mj-column>
    </mj-section>
  </mj-body>
</mjml>
`;
const CONTENT = {
  default_locale: "en",
  locales: {
    en: {
      subject: "Welcome to Acme, {{ user.props.first_name }}",
      preheader: "Three steps to get started",
      mjml: MJML,
      text: "Welcome, {{ user.props.first_name }}!\nOpen your dashboard: {{ vars.cta_url }}",
    },
    de: {
      subject: "Willkommen bei Acme, {{ user.props.first_name }}",
      preheader: "Drei Schritte zum Start",
      mjml: MJML.replace("Welcome", "Willkommen"),
      text: "Willkommen!",
    },
  },
};
const TSX = `---
render: static
---
import { Body, Button, Container, Heading, Html, Text } from "react-email";
import { Each, If, V, v } from "@ket/ui-kit/email";

export default function Welcome() {
  return (
    <Html>
      <Body style={{ background: "#f4f4f5", fontFamily: "system-ui, sans-serif" }}>
        <Container style={{ maxWidth: 560, padding: 24 }}>
          <Heading>Welcome, <V path="user.props.first_name" fallback="there" />!</Heading>
          <If when="user.props.plan == 'pro'" else={<Text>Upgrade any time from Settings.</Text>}>
            <Text>Thanks for being on Pro.</Text>
          </If>
          <Each of="vars.steps" as="step">
            {(step: any) => <Text>{"• " + step.title}</Text>}
          </Each>
          <Button href={v("vars.cta_url")}>Open your dashboard</Button>
          <Text style={{ fontSize: 12 }}>
            <V path="ket.postal_address" /> · <a href={v("ket.unsubscribe_url")}>Unsubscribe</a>
          </Text>
        </Container>
      </Body>
    </Html>
  );
}
`;
const TSX_HTML = `<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">
<html dir="ltr" lang="en"><head><meta content="text/html; charset=UTF-8" http-equiv="Content-Type"/></head>
<body style="background:#f4f4f5;font-family:system-ui, sans-serif">
<table align="center" width="100%" role="presentation" style="max-width:560px;padding:24px"><tbody><tr><td>
<h1>Welcome, {{ user.props.first_name | default: "there" }}!</h1>
{% if user.props.plan == 'pro' %}<p>Thanks for being on Pro.</p>{% else %}<p>Upgrade any time from Settings.</p>{% endif %}
{% for step in vars.steps %}<p>• {{ step.title }}</p>{% endfor %}
<a href="{{ vars.cta_url }}" style="display:inline-block;text-decoration:none">Open your dashboard</a>
<p style="font-size:12px">{{ ket.postal_address }} · <a href="{{ ket.unsubscribe_url }}">Unsubscribe</a></p>
</td></tr></tbody></table></body></html>`;
const tpl = <T extends Record<string, unknown>>(o: T) => ({
  project_id: "prj_app",
  category: "transactional",
  source: "stored",
  topic: null,
  repo_paths: null,
  vars_schema: { type: "object", properties: { cta_url: { type: "string" } } },
  current_version: 1,
  version: null,
  created_at: ago(60 * 24 * 60),
  updated_at: ago(60 * 24 * 2),
  ...o,
});
const TEMPLATES = [
  tpl({
    id: "tpl_welcome",
    key: "welcome",
    name: "Welcome email",
    channel: "email",
    current_version: 7,
    version: {
      version: 7,
      commit: null,
      content: CONTENT,
      warnings: [],
      created_at: ago(60 * 26),
      created_by: "mem_1",
    },
  }),
  tpl({
    id: "tpl_receipt",
    key: "receipt",
    name: "Receipt",
    channel: "email",
    source: "repo",
    current_version: 0,
    repo_paths: {
      default_locale: "en",
      locales: { en: { body: "messages/receipt.mjml", text: "messages/receipt.txt" } },
    },
    version: {
      version: 0,
      commit: "9f2c4e1b7a",
      content: CONTENT,
      warnings: [],
      created_at: ago(60 * 5),
      created_by: "git",
    },
  }),
  tpl({
    id: "tpl_welcome_react",
    key: "welcome-react",
    name: "Welcome email (React)",
    channel: "email",
    current_version: 3,
    version: {
      version: 3,
      commit: null,
      content: {
        default_locale: "en",
        locales: {
          en: { subject: "Welcome to Acme, {{ user.props.first_name }}", tsx: TSX },
          de: { subject: "Willkommen bei Acme", tsx: TSX.replace("Welcome,", "Willkommen,") },
        },
      },
      warnings: [],
      created_at: ago(60 * 3),
      created_by: "mem_1",
    },
  }),
  tpl({
    id: "tpl_digest",
    key: "weekly-digest",
    name: "Weekly product digest for customers on the annual enterprise plan",
    channel: "email",
    category: "marketing",
    topic: "product_updates",
    current_version: 12,
  }),
  tpl({
    id: "tpl_slack",
    key: "churn-alert",
    name: "Churn risk alert",
    channel: "slack",
    category: "operational",
    current_version: 3,
  }),
  tpl({
    id: "tpl_iam",
    key: "upgrade-card",
    name: "Upgrade card",
    channel: "in_app",
    category: "marketing",
    current_version: 2,
  }),
  tpl({
    id: "tpl_hook",
    key: "crm-event",
    name: "CRM event payload",
    channel: "webhook",
    category: "operational",
    current_version: 1,
  }),
];
const PREVIEW_HTML = `<div style="max-width:560px;margin:0 auto;font-family:system-ui,sans-serif;color:#18181b">
<h1 style="font-size:22px;margin:0 0 12px">Welcome, Ada!</h1>
<p>Your workspace is ready. Invite your team to get the most out of it.</p>
<p><a href="#" style="display:inline-block;background:#18181b;color:#fff;padding:10px 18px;border-radius:6px;text-decoration:none">Open your dashboard</a></p>
<p style="font-size:12px;color:#71717a">Acme Inc, 1 Main St, Springfield · <a href="#">Unsubscribe</a></p></div>`;
const templateOps = {
  "members.list": {
    members: [
      {
        id: "mem_1",
        email: "ada@example.com",
        name: "Ada Lovelace",
        role: "owner",
        grants: [],
        disabled: false,
      },
    ],
    next: null,
  },
  "templates.list": { templates: TEMPLATES, next: null },
  "templates.get": (i: Record<string, unknown>) =>
    TEMPLATES.find((x) => x.key === i.key) ?? TEMPLATES[0],
  "templates.capabilities": {
    channels: ["email", "in_app", "webhook", "slack", "discord"],
    filters: ["date", "money", "number", "json", "utm", "track_link", "notrack", "raw", "upcase"],
    mjml: true,
    namespace: {
      ket: ["unsubscribe_url", "preferences_url", "postal_address", "referral_url"],
      user: ["id", "props"],
      vars: ["cta_url"],
    },
    parts: {
      email: ["subject", "preheader", "mjml", "html", "tsx", "text"],
      slack: ["subject", "text"],
      discord: ["subject", "text"],
      webhook: ["subject", "json"],
      in_app: ["json"],
    },
  },
  "templates.validate": (i: Record<string, unknown>) => {
    const locales =
      (i.content as { locales?: Record<string, Record<string, string>> } | undefined)?.locales ??
      {};
    const react = Object.values(locales).some((l) => l.tsx !== undefined);
    return {
      valid: true,
      errors: [],
      warnings: ["vars.cta_url has no default; sends without it render an empty link"],
      flags: [],
      mjml: true,
      compiled: react
        ? {
            default_locale: "en",
            locales: Object.fromEntries(
              Object.keys(locales).map((l) => [
                l,
                { subject: locales[l].subject, html: TSX_HTML, format: "tsx", render: "static" },
              ]),
            ),
          }
        : null,
    };
  },
  "templates.render_preview": (i: Record<string, unknown>) => ({
    html: PREVIEW_HTML,
    text: "Welcome, Ada!\nOpen your dashboard: https://app.acme.dev",
    subject: i.locale === "de" ? "Willkommen bei Acme, Ada" : "Welcome to Acme, Ada",
    preheader: "Three steps to get started",
    data: null,
    locale: i.locale ?? "en",
    version: 7,
    unknown_vars: 0,
    errors: [],
    headers: {},
  }),
  "templates.versions": {
    versions: [7, 6, 5, 4].map((v) => ({
      version: v,
      commit: null,
      warnings: v === 5 ? ["preheader longer than 100 characters"] : [],
      created_at: ago(60 * 24 * (8 - v) * 3),
      created_by: "mem_1",
    })),
    next: null,
  },
  "topics.list": {
    topics: [
      {
        id: "sub_1",
        project_id: "prj_app",
        key: "product_updates",
        name: "Product updates",
        channels: ["email"],
        default_status: "opted_in",
        created_at: ago(9000),
        updated_at: ago(9000),
      },
    ],
    next: null,
  },
  "channels.list": { connections: CONNECTIONS, next: null },
};

// --- broadcasts -----------------------------------------------------------------------------------------------------

const bc = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  description: null,
  kind: "broadcast",
  status: "draft",
  cohort: "coh_trial",
  at: null,
  recurrence: null,
  next_run_at: null,
  eta_seconds: null,
  live_version: null,
  runs: 0,
  run: null,
  draft: {
    nodes: {
      send: { type: "send", channel: "email", template: "weekly-digest" },
      exit: { type: "exit" },
    },
  },
  draft_rev: 1,
  created_at: ago(60 * 24 * 10),
  updated_at: ago(60 * 3),
  ...o,
});
const BROADCASTS = [
  bc({
    id: "jrn_dec",
    key: "december-newsletter",
    name: "December newsletter",
    status: "live",
    at: ahead(60 * 30),
    next_run_at: ahead(60 * 30),
    live_version: 1,
    cohort: "coh_active",
  }),
  bc({
    id: "jrn_weekly",
    key: "weekly-digest",
    name: "Weekly digest",
    status: "live",
    at: ago(60 * 24 * 21),
    recurrence: "rrule:FREQ=WEEKLY",
    next_run_at: ahead(60 * 24 * 2),
    live_version: 3,
    runs: 3,
    run: {
      run: 3,
      state: "planned",
      planned: 12480,
      chunks: 13,
      started_at: ago(60 * 24 * 5),
      planned_at: ago(60 * 24 * 5),
      cancelled_at: null,
      version: 3,
    },
  }),
  bc({
    id: "jrn_launch",
    key: "launch-announcement",
    name: "Launch announcement for the new analytics workspace and the AI assistant",
    status: "live",
    live_version: 1,
    runs: 1,
    run: {
      run: 1,
      state: "cancelled",
      planned: 4000,
      chunks: 4,
      started_at: ago(60 * 24 * 12),
      planned_at: ago(60 * 24 * 12),
      cancelled_at: ago(60 * 24 * 12 - 2),
      version: 1,
    },
  }),
  bc({ id: "jrn_draft", key: "spring-sale", name: "Spring sale", cohort: "coh_lapsed" }),
];
const COHORTS = {
  cohorts: [
    { id: "coh_trial", name: "Trial users" },
    { id: "coh_active", name: "Active last 30 days" },
    { id: "coh_lapsed", name: "Lapsed customers" },
  ],
  next: null,
};

// --- in-app ---------------------------------------------------------------------------------------------------------

const iam = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  status: "draft",
  starts_at: null,
  ends_at: null,
  version: 1,
  created_at: ago(60 * 24 * 20),
  updated_at: ago(60 * 4),
  ...o,
});
const MESSAGES = [
  iam({
    id: "iam_up",
    key: "upgrade-modal",
    kind: "modal",
    status: "live",
    version: 4,
    spec: {
      audience: "user.props.plan == 'free'",
      content: {
        title: "Upgrade to Pro",
        body: "Unlimited projects, SSO and priority support. Try it free for 14 days.",
        buttons: [
          { label: "Start trial", action: { type: "url", url: "/upgrade" } },
          { label: "Not now", action: { type: "dismiss" } },
        ],
      },
      delay_ms: 2000,
      frequency: { dismiss_forever: true, max_impressions: 3, per_ms: 604800000 },
      priority: 50,
      trigger: { event: "$pageview", where: "ctx.path.startsWith('/billing')" },
    },
  }),
  iam({
    id: "iam_ban",
    key: "maintenance-banner",
    kind: "banner",
    status: "paused",
    spec: {
      content: {
        title: "Scheduled maintenance",
        body: "Saturday 02:00–03:00 UTC. Syncs pause during the window.",
        position: "top",
      },
      priority: 80,
      trigger: { url: "/app*" },
    },
  }),
  iam({
    id: "iam_tip",
    key: "new-filters-tooltip",
    kind: "tooltip",
    spec: {
      content: {
        title: "New: saved filters",
        body: "Save any filter set and share it with your team.",
      },
      trigger: { flag: "saved-filters", variant: "on" },
      priority: 10,
    },
  }),
  iam({
    id: "iam_nps",
    key: "nps-after-onboarding",
    kind: "survey",
    status: "live",
    spec: { survey: "nps", trigger: { event: "onboarding_completed" } },
  }),
  iam({
    id: "iam_slide",
    key: "referral-slide-in-for-customers-who-invited-at-least-three-teammates",
    kind: "slide_in",
    spec: {
      audience: "'power_users' in user.cohorts",
      content: {
        title: "Give a month, get a month",
        body: "Share your link and both of you get a month of Pro.",
        position: "bottom-right",
        buttons: [{ label: "Get my link", action: { type: "event", event: "referral_opened" } }],
      },
      trigger: { screen: "Dashboard" },
    },
  }),
];
const inAppOps = {
  "in_app.list": { messages: MESSAGES, next: null },
  "in_app.get": (i: Record<string, unknown>) =>
    MESSAGES.find((m) => m.key === i.key) ?? MESSAGES[0],
  "flags.validate_expression": { valid: true, locality: "server", errors: [] },
  "surveys.list": {
    surveys: [{ id: "srv_1", key: "nps", name: "NPS", archived: false }],
    next: null,
  },
};

// --- deliveries -----------------------------------------------------------------------------------------------------

const STAT = [
  "delivered",
  "opened",
  "clicked",
  "suppressed",
  "bounced",
  "deferred",
  "sent",
  "failed",
  "queued",
  "complained",
];
const DELIVERIES = STAT.map((status, i) => ({
  id: `dlv_${i}`,
  env_id: ENV,
  user_id: `usr_01jd${(4512 + i * 97).toString(36)}q8f`,
  channel: i === 6 ? "slack" : "email",
  connection_id: "chn_pm",
  provider: i === 6 ? "slack" : "postmark",
  category: i % 3 ? "transactional" : "marketing",
  topic: i % 3 ? null : "product_updates",
  template_id: i % 2 ? "tpl_receipt" : "tpl_welcome",
  template_version: 7,
  journey_id: i < 4 ? "jrn_weekly" : null,
  journey_version: i < 4 ? 3 : null,
  node_id: i < 4 ? "send" : null,
  source: i < 4 ? "broadcast" : i === 6 ? "script" : "api",
  status,
  reason:
    status === "suppressed"
      ? "cap"
      : status === "bounced"
        ? "hard_bounce: 550 5.1.1 mailbox does not exist"
        : status === "deferred"
          ? "quiet_hours"
          : status === "failed"
            ? "provider_error: 429 rate limited"
            : null,
  provider_message_id: ["delivered", "opened", "clicked", "bounced", "sent", "complained"].includes(
    status,
  )
    ? `b7bc2f4a-e38e-4336-af7d-e6c392c2f8${i}`
    : null,
  attempts: status === "failed" ? 3 : 1,
  sent_at: ago(i * 37 + 3),
  history: [
    { status: "queued", reason: null, at: ago(i * 37 + 4) },
    ...(status !== "queued"
      ? [
          {
            status: status === "suppressed" || status === "deferred" ? status : "sent",
            reason: null,
            at: ago(i * 37 + 3),
          },
        ]
      : []),
    ...(["delivered", "opened", "clicked"].includes(status)
      ? [{ status: "delivered", reason: null, at: ago(i * 37 + 2) }]
      : []),
    ...(["opened", "clicked"].includes(status)
      ? [{ status: "opened", reason: null, at: ago(i * 37) }]
      : []),
  ],
  created_at: ago(i * 37 + 4),
  updated_at: ago(i * 37),
}));
const deliveryOps = {
  "deliveries.list": { deliveries: DELIVERIES, next: null },
  "deliveries.get": (i: Record<string, unknown>) => DELIVERIES.find((d) => d.id === i.id),
  "templates.list": { templates: TEMPLATES, next: null },
  "journeys.list": {
    journeys: [{ id: "jrn_onb", name: "Onboarding", kind: "triggered" }],
    next: null,
  },
  "broadcasts.list": { broadcasts: BROADCASTS, next: null },
  "suppressions.list": {
    suppressions: ["hard_bounce", "complaint", "unsubscribe_all", "manual", "invalid"].map(
      (reason, i) => ({
        channel: "email",
        address_hash: `973dfe463ec85785f5f95af5ba3906eedb2d931c24e69824a89ea65dba4e81${i}b`,
        reason,
        created_at: ago(i * 600 + 30),
      }),
    ),
    next: null,
  },
};

// --- links and referrals --------------------------------------------------------------------------------------------

const LINKS = [
  {
    id: "lnk_1",
    env_id: ENV,
    slug: "spring",
    url: "https://go.acme.dev/l/spring",
    name: "Spring campaign hero",
    destination_url: "https://acme.dev/pricing",
    target: "https://acme.dev/pricing?utm_source=newsletter&utm_medium=email&utm_campaign=spring",
    utm: { source: "newsletter", medium: "email", campaign: "spring" },
    expires_at: ahead(60 * 24 * 30),
    archived_at: null,
    click_filters: true,
    created_by: "mem_1",
    inserted_at: ago(60 * 24 * 6),
    updated_at: ago(60 * 24 * 6),
  },
  {
    id: "lnk_2",
    env_id: ENV,
    slug: "k9x2Pq",
    url: "https://go.acme.dev/l/k9x2Pq",
    name: null,
    destination_url:
      "https://acme.dev/blog/how-we-cut-our-onboarding-time-in-half-with-feature-flags-and-session-replay",
    target: "https://acme.dev/blog/how-we-cut",
    utm: { source: "linkedin", medium: "social" },
    expires_at: null,
    archived_at: null,
    created_by: "mem_1",
    inserted_at: ago(60 * 24 * 14),
    updated_at: ago(60 * 24 * 14),
  },
  {
    id: "lnk_3",
    env_id: ENV,
    slug: "webinar",
    url: "https://go.acme.dev/l/webinar",
    name: "Webinar sign-up",
    destination_url: "https://acme.dev/webinar",
    target: "https://acme.dev/webinar",
    utm: {},
    expires_at: null,
    archived_at: null,
    created_by: "mem_1",
    inserted_at: ago(60 * 24 * 40),
    updated_at: ago(60 * 24 * 40),
  },
];
const byDay = Array.from({ length: 14 }, (_, i) => ({
  day: new Date(Date.now() - (13 - i) * 86_400_000).toISOString().slice(0, 10),
  clicks: Math.round(40 + 30 * Math.sin(i / 2)),
  filtered: Math.round(6 + 4 * Math.cos(i / 3)),
}));
const FILTER_PRESETS = [
  ["known_bots", "Known bots", []],
  ["search_engines", "Search engines", ["Googlebot", "bingbot", "DuckDuckBot", "YandexBot"]],
  ["ai_crawlers", "AI crawlers", ["GPTBot", "ChatGPT-User", "ClaudeBot", "PerplexityBot"]],
  ["social_previews", "Social media embeds", ["facebookexternalhit", "Twitterbot", "Slackbot"]],
  ["non_browser", "Non-browser UAs", ["curl/", "Wget", "python-requests", "Go-http-client"]],
  ["monitoring", "Uptime and monitoring", ["UptimeRobot", "Pingdom", "StatusCake"]],
  ["security_scanners", "Security scanners", ["zgrab", "masscan", "Nuclei", "sqlmap"]],
].map(([id, name, ua]) => ({
  id,
  name,
  version: 1,
  ua,
  empty_ua: id === "non_browser",
  known_bots: id === "known_bots",
}));
const filterTest = (i: Record<string, unknown>) => {
  const ua = String(i.user_agent ?? "");
  const f = i.filters as { presets_block?: string[] } | undefined;
  return /gptbot/i.test(ua) && f?.presets_block?.includes("ai_crawlers")
    ? {
        counted: false,
        rule: { list: "block", type: "ua", value: "GPTBot", preset: "ai_crawlers" },
        overridden: null,
        link_filters: true,
      }
    : { counted: true, rule: null, overridden: null, link_filters: true };
};
const PROGRAMS = [
  {
    id: "rfp_1",
    env_id: ENV,
    key: "friends",
    name: "Give a month, get a month",
    status: "active",
    conversion_event: "subscription_started",
    destination_url: "https://acme.dev/signup",
    rules: { block_same_device: true, max_rewards_per_referrer: 10, window_days: 30 },
    checked_until: ago(8),
    inserted_at: ago(60 * 24 * 90),
    updated_at: ago(60 * 24 * 2),
  },
  {
    id: "rfp_2",
    env_id: ENV,
    key: "agency-partners",
    name: "Agency partners",
    status: "paused",
    conversion_event: "workspace_created",
    destination_url: "https://acme.dev/partners",
    rules: { block_same_device: false, max_rewards_per_referrer: null, window_days: 90 },
    checked_until: null,
    inserted_at: ago(60 * 24 * 200),
    updated_at: ago(60 * 24 * 30),
  },
];
const linkOps = {
  "links.list": { links: LINKS, next: null },
  "links.settings_get": {
    links_base_url: "https://go.acme.dev/l",
    referrals_base_url: null,
    filters: {
      ua_block: [
        "/^python-/",
        "AcmeLoadTester/2.4 (internal; +https://wiki.acme.dev/load-testing)",
      ],
      ua_allow: [],
      ip_block: ["10.0.0.0/8", "2001:db8:acme::/48"],
      ip_allow: ["203.0.113.7"],
      presets_block: ["ai_crawlers", "non_browser", "monitoring"],
      presets_allow: [],
    },
  },
  "links.filter_presets": { presets: FILTER_PRESETS },
  "links.filter_test": filterTest,
  "links.stats": {
    link: "lnk_1",
    slug: "spring",
    clicks: 812,
    visitors: 604,
    filtered: 97,
    by_day: byDay,
  },
  "referrals.list_programs": { programs: PROGRAMS, next: null },
  "referrals.stats": {
    program: "friends",
    program_id: "rfp_1",
    codes: 1240,
    clicks: 3880,
    conversions: 212,
    conversion_rate: 0.0546,
    blocked: { same_device: 14, self_referral: 3 },
    top_referrers: [
      { user_id: "usr_01jdx8q8f", conversions: 18 },
      { user_id: "usr_01jdk2m1a", conversions: 11 },
    ],
  },
};

// --- CRM ------------------------------------------------------------------------------------------------------------

const DESTS = [
  {
    id: "sdn_hs",
    env_id: ENV,
    kind: "hubspot",
    name: "HubSpot (sales)",
    config: { id_property: "ket_user_id" },
    secret_keys: ["token"],
    verified_at: ago(60 * 3),
    created_at: ago(60 * 24 * 50),
    updated_at: ago(60 * 24 * 5),
  },
  {
    id: "sdn_sf",
    env_id: ENV,
    kind: "salesforce",
    name: "Salesforce",
    config: { base_url: "https://acme.my.salesforce.com", object: "Contact" },
    secret_keys: ["client_id", "client_secret", "refresh_token"],
    verified_at: null,
    created_at: ago(60 * 24 * 20),
    updated_at: ago(60 * 24 * 20),
  },
  {
    id: "sdn_wh",
    env_id: ENV,
    kind: "webhook",
    name: "Internal CRM bridge",
    config: { url: "https://crm.acme.internal/ket" },
    secret_keys: ["signing_secret"],
    signing_secret: "set",
    verified_at: ago(60 * 24),
    created_at: ago(60 * 24 * 10),
    updated_at: ago(60 * 24 * 10),
  },
];
const sy = <T extends Record<string, unknown>>(o: T) => ({
  env_id: ENV,
  kind: "crm",
  destination_ref: null,
  match_on: "email",
  on_exit: "unset",
  properties: [
    { from: "plan", to: "ket_plan" },
    { from: "seats", to: "ket_seats" },
  ],
  schedule: "every_1h",
  status: "active",
  failure_streak: 0,
  last_result: { added: 120, updated: 4, removed: 2, skipped: 3, failed: 0, errors: [] },
  last_synced_at: ago(22),
  created_at: ago(60 * 24 * 30),
  updated_at: ago(60 * 24 * 2),
  ...o,
});
const SYNCS = [
  sy({
    id: "asy_trial",
    cohort_id: "coh_trial",
    destination_id: "sdn_hs",
    membership: { mode: "list", name: "Ket trial users" },
    destination_ref: "8812",
  }),
  sy({
    id: "asy_lapsed",
    cohort_id: "coh_lapsed",
    destination_id: "sdn_sf",
    membership: { mode: "property", name: "ket_lapsed" },
    status: "failing",
    failure_streak: 3,
    last_result: {
      added: 0,
      updated: 0,
      removed: 0,
      skipped: 0,
      failed: 41,
      errors: [
        { user_id: "usr_01jdx8q8f", message: "INVALID_SESSION_ID: Session expired or invalid" },
        { user_id: "usr_01jdk2m1a", message: "REQUIRED_FIELD_MISSING: LastName" },
      ],
    },
    last_synced_at: ago(65),
  }),
  sy({
    id: "asy_active",
    cohort_id: "coh_active",
    destination_id: "sdn_wh",
    membership: { mode: "tag", name: "active-30d" },
    schedule: "daily",
    status: "paused",
    last_synced_at: null,
    last_result: null,
  }),
];
const crmOps = {
  "sync_destinations.list": { destinations: DESTS, next: null },
  "audiences.list_syncs": { syncs: SYNCS, next: null },
  "audiences.get_sync": (i: Record<string, unknown>) =>
    SYNCS.find((s) => s.id === i.id) ?? SYNCS[0],
  "audiences.preview_sync": {
    adds: 18,
    updates: 6,
    removes: 2,
    skipped: 3,
    dsr_pending: 1,
    samples: [
      {
        action: "add",
        user_id: "usr_01jdx8q8f",
        match: "ada@example.com",
        props: { ket_plan: "pro", ket_seats: 12 },
      },
      { action: "remove", user_id: "usr_01jdk2m1a", match: "grace@example.com", props: {} },
    ],
  },
  "audiences.list_sync_members": {
    members: Array.from({ length: 6 }, (_, i) => ({
      user_id: `usr_01jd${(800 + i * 31).toString(36)}m${i}`,
      remote_id: String(5100 + i),
      ket_created: i % 2 === 0,
      dsr: i === 5,
      updated_at: ago(22 + i * 60),
    })),
    next: null,
  },
  "cohorts.list": COHORTS,
};

// --- preferences ----------------------------------------------------------------------------------------------------

const prefOps = {
  "topics.list": {
    topics: [
      {
        id: "sub_1",
        project_id: "prj_app",
        key: "product_updates",
        name: "Product updates",
        channels: ["email"],
        default_status: "opted_in",
        created_at: ago(90000),
        updated_at: ago(9000),
      },
      {
        id: "sub_2",
        project_id: "prj_app",
        key: "tips",
        name: "Tips and tutorials",
        channels: ["email", "in_app"],
        default_status: "opted_out",
        created_at: ago(80000),
        updated_at: ago(8000),
      },
      {
        id: "sub_3",
        project_id: "prj_app",
        key: "events_and_webinars_in_your_region",
        name: "Events and webinars in your region",
        channels: ["email"],
        default_status: "opted_out",
        created_at: ago(70000),
        updated_at: ago(7000),
      },
    ],
    next: null,
  },
  "messaging_settings.get": {
    env_id: ENV,
    caps: [
      { channel: "email", category: "marketing", max: 3, per_ms: 604800000 },
      { channel: "in_app", category: "marketing", max: 1, per_ms: 86400000 },
    ],
    on_cap: "defer",
    opt_in_everywhere: false,
    postal_address: "Acme Inc, 1 Main St, Springfield",
    quiet_hours: { from: "21:00", to: "08:00", channels: [], fallback_tz: "Europe/Rome" },
    preference_center: { logo_url: "https://acme.dev/brand/logo.svg", accent_color: "#4f46e5" },
  },
};

// --- offers ---------------------------------------------------------------------------------------------------------

const OFFERS = [
  {
    id: "ofr_winback",
    project_id: "prj_app",
    key: "winback",
    name: "Win-back discount",
    kind: "percent_off",
    description: "For customers who cancelled in the last 90 days.",
    client_visible: true,
    archived: false,
    constraints: { max: 30, default_ttl_ms: 604800000, max_active_per_user: 1 },
    inserted_at: ago(60 * 24 * 40),
    updated_at: ago(60 * 24 * 3),
  },
  {
    id: "ofr_trial",
    project_id: "prj_app",
    key: "extended-trial",
    name: "Extended trial",
    kind: "trial_days",
    description: null,
    client_visible: true,
    archived: false,
    constraints: { min: 7, max: 30 },
    inserted_at: ago(60 * 24 * 80),
    updated_at: ago(60 * 24 * 10),
  },
  {
    id: "ofr_credit",
    project_id: "prj_app",
    key: "support-credit",
    name: "Support credit for outage on the European cluster",
    kind: "amount_off_micros",
    description: null,
    client_visible: false,
    archived: false,
    constraints: { max: 50_000_000 },
    inserted_at: ago(60 * 24 * 5),
    updated_at: ago(60 * 24 * 5),
  },
  {
    id: "ofr_swag",
    project_id: "prj_app",
    key: "swag-pack",
    name: "Swag pack",
    kind: "custom",
    description: null,
    client_visible: true,
    archived: false,
    constraints: {},
    inserted_at: ago(60 * 24 * 120),
    updated_at: ago(60 * 24 * 60),
  },
];
const offerOps = {
  "offers.list": { offers: OFFERS, next: null },
  "offers.get": (i: Record<string, unknown>) => OFFERS.find((o) => o.id === i.id) ?? OFFERS[0],
  "offers.stats": {
    rows: [
      { offer: "winback", source: "journey", granted: 240, redeemed: 61, redeem_rate: 0.254 },
      { offer: "winback", source: "api", granted: 40, redeemed: 10, redeem_rate: 0.25 },
      { offer: "winback", source: "script", granted: 12, redeemed: 1, redeem_rate: 0.083 },
      { offer: "extended-trial", source: "agent", granted: 18, redeemed: 14, redeem_rate: 0.778 },
    ],
  },
};

// --- attribution ----------------------------------------------------------------------------------------------------

const CH = ["Email", "Paid Search", "Organic Search", "Social", "Referral", "Direct"];
const attributionOps = {
  "attribution.report": {
    group_by: "channel",
    kind: "attribution",
    lookback_days: 30,
    meta: { query_ms: 40 },
    timezone: "Europe/Rome",
    totals: { conversions: 412, revenue: 18240 },
    models: Object.fromEntries(
      [
        "first_touch",
        "last_touch",
        "last_non_direct",
        "linear",
        "time_decay",
        "position_based",
      ].map((m, k) => [
        m,
        CH.map((channel, i) => {
          const raw = Math.max(4, 120 / (i + 1) + k * 9 * Math.cos(i));
          // the split models give fractional credit sums
          const conversions = k < 3 ? Math.round(raw) : Math.round(raw * 10) / 10;
          return { channel, conversions, revenue: conversions * 44, share: conversions / 412 };
        }),
      ]),
    ),
  },
  "campaigns.report": {
    kind: "campaigns",
    lookback_days: 30,
    meta: { query_ms: 40 },
    model: "last_non_direct",
    timezone: "Europe/Rome",
    rows: [
      {
        campaign: "spring",
        channel: "Email",
        sessions: 4210,
        visitors: 3380,
        bounce_rate: 0.31,
        conversions: 182,
        converting_sessions: 170,
        conversion_rate: 0.043,
        revenue: 8010,
      },
      {
        campaign: "brand-search-eu",
        channel: "Paid Search",
        sessions: 2980,
        visitors: 2611,
        bounce_rate: 0.44,
        conversions: 96,
        converting_sessions: 90,
        conversion_rate: 0.032,
        revenue: 4224,
        spend: 1840,
        cost_per_conversion: 19.17,
        roas: 2.3,
      },
      {
        campaign: "linkedin-retargeting-q4-enterprise-decision-makers",
        channel: "Social",
        sessions: 1102,
        visitors: 1003,
        bounce_rate: 0.58,
        conversions: 21,
        converting_sessions: 20,
        conversion_rate: 0.019,
        revenue: 924,
      },
      {
        campaign: null,
        channel: "Referral",
        sessions: 640,
        visitors: 588,
        bounce_rate: 0.36,
        conversions: 30,
        converting_sessions: 29,
        conversion_rate: 0.047,
        revenue: 1320,
      },
    ],
  },
  "landing_pages.report": {
    kind: "landing_pages",
    meta: { query_ms: 30 },
    timezone: "Europe/Rome",
    rows: [
      {
        page: "/pricing",
        channel: "Organic Search",
        sessions: 5240,
        visitors: 4802,
        bounce_rate: 0.3,
        converting_sessions: 312,
        conversion_rate: 0.06,
      },
      {
        page: "/",
        channel: "Direct",
        sessions: 4880,
        visitors: 4011,
        bounce_rate: 0.41,
        converting_sessions: 201,
        conversion_rate: 0.041,
      },
      {
        page: "/blog/how-we-cut-our-onboarding-time-in-half-with-feature-flags-and-session-replay",
        channel: "Social",
        sessions: 1320,
        visitors: 1290,
        bounce_rate: 0.72,
        converting_sessions: 14,
        conversion_rate: 0.011,
      },
      {
        page: "/webinar",
        channel: "Email",
        sessions: 610,
        visitors: 580,
        bounce_rate: 0.22,
        converting_sessions: 88,
        conversion_rate: 0.144,
      },
    ],
  },
  "events.list_definitions": {
    definitions: [{ name: "subscription_started" }, { name: "signup_completed" }],
    next: null,
  },
  "events.list_properties": { properties: [], next: null },
};

// the attribution explorer (22 §10.5, #541): every model per channel, influenced counts, folded conversion paths
const EXPLORER_MODELS = [
  "first_touch",
  "last_touch",
  "last_non_direct",
  "linear",
  "time_decay",
  "position_based",
];
const explorerBase = {
  goal: { key: "subscription_started", name: "subscription_started", kind: "event" },
  lookback_days: 30,
  half_life_days: 7,
  exclude_direct: true,
  include_unattributed: false,
  repeat_conversions: false,
  filter_test_accounts: true,
  currency: "USD",
  timezone: "Europe/Rome",
  truncated: { conversions: 0, touchpoints: 0 },
  meta: { query_ms: 62, cached: false },
};
const EXPLORER_CH: [string, number, number, number][] = [
  // channel, visitors, influenced visitors, base conversions
  ["Paid Search", 8420, 212, 138],
  ["Email", 3310, 168, 104],
  ["Organic Search", 12940, 151, 72],
  ["Paid Social", 6105, 97, 41],
  ["Referral", 2280, 44, 23],
  ["Affiliates and partner newsletters (EU)", 940, 19, 9],
];
const explorerOps = {
  "attribution.compare": {
    ...explorerBase,
    group_by: "channel",
    models: EXPLORER_MODELS,
    rows: EXPLORER_CH.map(([channel, visitors, iv, n], i) => ({
      key: channel,
      label: channel,
      channel,
      visitors,
      influenced_visitors: iv,
      influenced_conversions: iv + 6,
      models: Object.fromEntries(
        EXPLORER_MODELS.map((m, k) => {
          // first touch favours discovery channels, last touch the closers; the split models in between
          const tilt = [1.25, 0.8, 0.9, 1, 0.97, 1.05][k] * (i % 2 === 0 ? 1 : 1.1);
          const raw = n * tilt;
          const conversions = k < 3 ? Math.round(raw) : Math.round(raw * 10) / 10;
          return [
            m,
            {
              conversions,
              conversion_rate: conversions / visitors,
              value: Math.round(conversions * 48.5 * 100) / 100,
              share: conversions / 387,
            },
          ];
        }),
      ),
    })),
    unattributed: null,
    totals: { conversions: 387, value: 18769.5, visitors: 33995 },
  },
  "attribution.paths": {
    ...explorerBase,
    group_by: "channel",
    lengths: [1, 2, 3, 4, 5],
    total_conversions: 387,
    paths: [
      [["Paid Search"], 74, 3589, 1800],
      [["Email"], 52, 2522, 5400],
      [["Organic Search", "Paid Search"], 41, 1988.5, 259200],
      [["Organic Search", "Email"], 33, 1600.5, 432000],
      [["Paid Social", "Paid Search"], 27, 1309.5, 172800],
      [["Organic Search"], 22, 1067, 2700],
      [["Paid Social", "Email", "Paid Search"], 14, 679, 604800],
      [["Organic Search", "Referral", "Email", "Paid Search"], 9, 436.5, 950400],
      [
        [
          "Affiliates and partner newsletters (EU)",
          "Organic Search",
          "Paid Social",
          "Email",
          "Paid Search",
          "Email",
        ],
        4,
        194,
        1468800,
      ],
      [["Referral"], 3, 145.5, 900],
    ].map(([steps, conversions, value, median]) => ({
      steps,
      length: (steps as string[]).length,
      conversions,
      value,
      median_seconds: median,
      share: (conversions as number) / 387,
    })),
  },
};

// --- ad spend (22 §10, #423) -----------------------------------------------------------------------------------------

const GOALS = [
  { key: "purchase", name: "Purchase", kind: "event", revenue: true, customer: false },
  { key: "signup", name: "Sign-up", kind: "event", revenue: false, customer: true },
];
const metrics = (spend: number, buys: number, signups: number, value: number, rep = 1.15) => ({
  spend,
  impressions: Math.round(spend * 310),
  clicks: Math.round(spend * 2.4),
  goals: {
    purchase: { conversions: buys, value, cost_per_conversion: buys ? spend / buys : null },
    signup: {
      conversions: signups,
      value: 0,
      cost_per_conversion: signups ? spend / signups : null,
    },
  },
  revenue: value,
  roas: spend ? value / spend : null,
  cost_per_customer: signups ? spend / signups : null,
  reported_conversions: Math.round(buys * rep),
  reported_value: value * rep,
  reported_roas: spend ? (value * rep) / spend : null,
  reported_cost_per_conversion: buys ? spend / (buys * rep) : null,
});
const SPEND_ROWS = [
  ["google_ads", "brand-search-eu", 4820, 96, 410, 12480],
  ["meta_ads", "spring-prospecting", 3910, 41, 288, 5330],
  [
    "linkedin_ads",
    "linkedin-retargeting-q4-enterprise-decision-makers-and-it-buyers",
    2650,
    9,
    61,
    6120,
  ],
  ["tiktok_ads", "creator-launch", 1180, 6, 92, 540],
] as const;
const spendReport = {
  model: "last_non_direct",
  group_by: "campaign",
  split_by: "none",
  timezone: "Europe/Rome",
  currency: "EUR",
  goals: GOALS,
  kpis: ["spend", "revenue", "roas", "conversions:purchase", "cost_per_customer"],
  rows: SPEND_ROWS.map(([platform, campaign, sp, b, su, v], i) => ({
    key: `${platform}:${campaign}`,
    label: campaign,
    platform,
    campaign,
    campaign_id: `cmp_${i + 1}`,
    ...metrics(sp, b, su, v),
    previous: metrics(sp * 0.88, b - 3, su - 20, v * 0.9),
    change: { spend: 0.136 },
  })),
  unattributed: metrics(740, 0, 0, 0),
  unpaid: {
    ...metrics(0, 58, 912, 4210),
    spend: null,
    roas: null,
    cost_per_customer: null,
    goals: {
      purchase: { conversions: 58, value: 4210, cost_per_conversion: null },
      signup: { conversions: 912, value: 0, cost_per_conversion: null },
    },
  },
  totals: { ...metrics(13300, 152, 851, 24470), previous: metrics(11700, 140, 770, 22020) },
  series: Array.from({ length: 30 }, (_, i) => {
    const d = new Date(Date.now() - (29 - i) * 86_400_000).toISOString().slice(0, 10);
    const sp = 380 + 90 * Math.sin(i / 3) + i * 4;
    const v = sp * (1.6 + 0.5 * Math.cos(i / 4));
    const b = Math.round(sp / 90);
    const su = Math.round(sp / 16);
    const goals = {
      purchase: { conversions: b, value: v, cost_per_conversion: sp / b },
      signup: { conversions: su, value: 0, cost_per_conversion: sp / su },
    };
    return { date: d, split: null, spend: sp, goals, revenue: v, roas: v / sp };
  }),
  coverage: 0.84,
  coverage_target: 0.9,
  truncated: false,
};
const spendSource = <T extends Record<string, unknown>>(o: T) => ({
  status: "ok",
  enabled: true,
  currency: "EUR",
  last_success_at: ago(42),
  last_error: null,
  last_run: { status: "ok", stats: { written: 412 } },
  ...o,
});
const MAPS = [
  {
    id: "acm_brand",
    name: "Brand search EU",
    platform: "google_ads",
    campaign_id: "cmp_1",
    utm_source: "google",
    utm_campaign: "brand_eu",
    enabled: true,
    inserted_at: ago(9000),
  },
  {
    id: "acm_linkedin",
    name: "LinkedIn retargeting for enterprise decision makers and IT buyers",
    platform: "linkedin_ads",
    campaign_pattern: "linkedin-retargeting-*",
    utm_source: "linkedin",
    utm_medium: "paid_social",
    enabled: false,
    inserted_at: ago(20000),
  },
];
// the typed fixes of #544 (ad_spend.diagnose / ad_spend.audit)
const fixAlias = {
  id: "add_source_alias:1kq2",
  kind: "add_source_alias",
  safe: true,
  title: "Add utm_source alias",
  op: "ad_spend_settings.update",
  input: { env_id: "env_production", add_source_aliases: { linkedin_ads: ["li"] } },
  preview: [
    { path: "source_aliases.linkedin_ads", before: ["linkedin"], after: ["linkedin", "li"] },
  ],
  undo: {
    op: "ad_spend_settings.update",
    input: { env_id: "env_production", remove_source_aliases: { linkedin_ads: ["li"] } },
    from_result: [],
  },
  page: null,
  params: null,
};
const fixMap = {
  id: "add_campaign_map:9xd1",
  kind: "add_campaign_map",
  safe: true,
  title: "Map campaign",
  op: "ad_campaign_maps.create",
  input: {
    env_id: "env_production",
    platform: "meta_ads",
    campaign_id: "cmp_2",
    utm_campaign: "spring_prospecting",
  },
  preview: [
    {
      path: "ad_campaign_maps",
      before: null,
      after: { platform: "meta_ads", campaign_id: "cmp_2", utm_campaign: "spring_prospecting" },
    },
  ],
  undo: { op: "ad_campaign_maps.delete", input: {}, from_result: ["id"] },
  page: null,
  params: null,
};
const fixCustomer = {
  id: "set_customer_goal:3a0p",
  kind: "set_customer_goal",
  safe: true,
  title: "Count Sign-up as new customers",
  op: "ad_spend_settings.update",
  input: { env_id: "env_production", goals: [] },
  preview: [
    {
      path: "goals.signup",
      before: { kind: "event", name: "Sign-up", event: "signup_completed" },
      after: { kind: "event", name: "Sign-up", event: "signup_completed", customer: true },
    },
  ],
  undo: {
    op: "ad_spend_settings.update",
    input: { env_id: "env_production", goals: [] },
    from_result: [],
  },
  page: null,
  params: null,
};
const fixReconnect = {
  id: "reconnect_install:77ab",
  kind: "reconnect_install",
  safe: false,
  title: "Reconnect Meta Ads",
  op: null,
  input: null,
  preview: [],
  undo: null,
  page: "integrations",
  params: { source_id: "ads_meta", integration_id: "int_meta" },
};
const fixConnect = {
  id: "connect_source:q81z",
  kind: "connect_source",
  safe: false,
  title: "Connect a spend source",
  op: null,
  input: null,
  preview: [],
  undo: null,
  page: "sources",
  params: { platform: "linkedin_ads", kind: "integration" },
};
const diagnosis = {
  ready: 3,
  total: 6,
  readiness: [
    {
      key: "spend_connected",
      ok: false,
      detail: { sources: 4, stale: ["Meta Ads"] },
      fixes: [fixReconnect],
    },
    { key: "goal", ok: true, detail: { goals: 2 }, fixes: [] },
    { key: "revenue_goal", ok: true, detail: null, fixes: [] },
    { key: "customer_goal", ok: false, detail: null, fixes: [fixCustomer] },
    { key: "coverage", ok: false, detail: { value: 0.714, target: 0.9 }, fixes: [fixMap] },
    { key: "versions", ok: true, detail: { due: [] }, fixes: [] },
  ],
  sources: [],
  coverage: { value: 0.714, target: 0.9, platforms: [] },
  issues: {
    not_linked: 2,
    name_collision: 1,
    missing_source: 1,
    unknown_source: 1,
    source_mismatch: 0,
    untagged_spend: 1,
  },
  detected: [{ platform: "linkedin_ads", sessions: 840, click_sessions: 312, kind: "integration" }],
  fixes: [fixReconnect, fixCustomer, fixMap, fixAlias, fixConnect],
  currency: "EUR",
  analytics_error: null,
};
const audit = {
  currency: "EUR",
  coverage: 0.714,
  counts: diagnosis.issues,
  issues: [
    {
      type: "not_linked",
      count: 2,
      spend: 5090,
      sessions: null,
      samples: [
        {
          platform: "meta_ads",
          campaign_id: "cmp_2",
          campaign_name: "Spring Prospecting",
          spend: 3910,
        },
        {
          platform: "tiktok_ads",
          campaign_id: "cmp_4",
          campaign_name: "Creator launch (wave 2)",
          spend: 1180,
        },
      ],
      fixes: [fixMap],
    },
    {
      type: "name_collision",
      count: 1,
      spend: 2400,
      sessions: null,
      samples: [
        {
          name: "retargeting",
          spend: 2400,
          campaigns: [
            {
              platform: "google_ads",
              campaign_id: "cmp_7",
              campaign_name: "Retargeting",
              spend: 1500,
            },
            {
              platform: "meta_ads",
              campaign_id: "cmp_8",
              campaign_name: "Retargeting",
              spend: 900,
            },
          ],
        },
      ],
      fixes: [],
    },
    {
      type: "missing_source",
      count: 1,
      spend: null,
      sessions: 214,
      samples: [
        {
          utm_campaign: "summer_launch",
          platform: "google_ads",
          sessions: 214,
          hint: "tracking_template",
        },
      ],
      fixes: [],
    },
    {
      type: "unknown_source",
      count: 1,
      spend: null,
      sessions: 312,
      samples: [{ utm_source: "li", utm_campaigns: ["b2b_q3", "webinar_eu"], sessions: 312 }],
      fixes: [fixAlias],
    },
    {
      type: "untagged_spend",
      count: 1,
      spend: 640,
      sessions: null,
      samples: [{ platform: "reddit_ads", campaigns: 3, spend: 640, hint: "tracking_template" }],
      fixes: [],
    },
  ],
  spend_campaigns: [
    {
      platform: "google_ads",
      campaign_id: "cmp_1",
      campaign_name: "Brand search EU",
      spend: 4820,
      linked: true,
    },
    {
      platform: "meta_ads",
      campaign_id: "cmp_2",
      campaign_name: "Spring Prospecting",
      spend: 3910,
      linked: false,
    },
    {
      platform: "tiktok_ads",
      campaign_id: "cmp_4",
      campaign_name: "Creator launch (wave 2)",
      spend: 1180,
      linked: false,
    },
  ],
  utm_campaigns: [
    {
      utm_campaign: "brand_eu",
      sessions: 3112,
      sources: ["google"],
      matched: true,
      platform: "google_ads",
    },
    {
      utm_campaign: "spring_prospecting",
      sessions: 4210,
      sources: ["facebook", "ig"],
      matched: false,
      platform: "meta_ads",
    },
    {
      utm_campaign: "creator-launch-w2",
      sessions: 610,
      sources: ["tiktok"],
      matched: false,
      platform: "tiktok_ads",
    },
    { utm_campaign: "b2b_q3", sessions: 180, sources: ["li"], matched: false, platform: null },
  ],
};
const adSpendOps = {
  "ad_spend.report": spendReport,
  "ad_spend.diagnose": diagnosis,
  "ad_spend.audit": audit,
  "ad_spend_sources.list": {
    sources: [
      spendSource({
        id: "ads_google",
        name: "Google Ads (EU account)",
        kind: "integration",
        platform: "google_ads",
      }),
      spendSource({
        id: "ads_meta",
        name: "Meta Ads",
        kind: "integration",
        platform: "meta_ads",
        status: "error",
        last_error: "token expired",
        last_success_at: ago(4000),
      }),
      spendSource({
        id: "ads_csv",
        name: "TikTok and Reddit monthly export uploaded by finance",
        kind: "upload",
        platform: null,
        last_run: null,
      }),
      spendSource({
        id: "ads_sheet",
        name: "LinkedIn spend sheet",
        kind: "sheet",
        platform: "linkedin_ads",
        currency: "USD",
      }),
    ],
    next: null,
  },
  "ad_campaign_maps.list": { maps: MAPS, next: null },
  "ad_campaign_maps.suggest": {
    currency: "EUR",
    suggestions: [
      {
        platform: "meta_ads",
        campaign_id: "cmp_2",
        campaign_name: "Spring Prospecting",
        spend: 3910,
        utm_campaign: "spring_prospecting",
        sessions: 4210,
        score: 0.92,
      },
      {
        platform: "tiktok_ads",
        campaign_id: "cmp_4",
        campaign_name: "Creator launch (wave 2)",
        spend: 1180,
        utm_campaign: "creator-launch-w2",
        sessions: 610,
        score: 0.71,
      },
    ],
  },
  "ad_campaign_maps.preview": {
    currency: "EUR",
    spend: 4820,
    sessions: 3112,
    campaigns: [
      {
        platform: "google_ads",
        campaign_id: "cmp_1",
        campaign_name: "Brand search EU",
        spend: 4820,
      },
    ],
    touches: [
      {
        utm_source: "google",
        utm_medium: "cpc",
        utm_campaign: "brand_eu",
        utm_id: null,
        sessions: 3112,
      },
    ],
  },
  "ad_spend_settings.get": {
    source_aliases: {
      google_ads: ["google", "adwords"],
      meta_ads: ["facebook", "fb", "instagram", "ig", "meta"],
    },
    default_aliases: {
      google_ads: ["google", "adwords"],
      meta_ads: ["facebook", "fb", "instagram", "ig", "meta"],
    },
    aliases_customized: false,
    goals: [
      {
        key: "purchase",
        kind: "event",
        name: "Purchase",
        event: "purchase_completed",
        revenue: true,
      },
      { key: "sign_up", kind: "event", name: "Sign-up", event: "signup_completed", customer: true },
    ],
    kpis: ["spend", "revenue", "roas", "conversions:purchase", "cost_per_customer"],
    match_coverage_target: 90,
    filter_test_accounts: true,
    test_account_filters: [{ scope: "user", prop: "email", op: "contains", value: "@acme.com" }],
  },
};

const explorerShotOps = {
  ...explorerOps,
  "ad_spend_settings.get": adSpendOps["ad_spend_settings.get"],
};

const s = (
  name: string,
  route: string,
  ops: Record<string, unknown>,
  extra: Partial<Shot> = {},
): Shot => ({
  area: "marketing",
  name,
  route: `${P}${route}`,
  ops,
  widths: W,
  ...extra,
});

export const MARKETING_SHOTS: Shot[] = [
  s("channels", "/messaging/channels", channelOps),
  s("channels-connect", "/messaging/channels", channelOps, { click: "Connect channel" }),
  s("templates", "/messaging/templates", templateOps),
  s("template-editor", "/messaging/templates/welcome", templateOps, {
    waitFor: "Welcome to Acme, Ada",
  }),
  s("template-repo", "/messaging/templates/receipt", templateOps),
  s("template-react", "/messaging/templates/welcome-react", templateOps, {
    waitFor: "Welcome to Acme, Ada",
  }),
  s("template-react-output", "/messaging/templates/welcome-react", templateOps, {
    waitFor: "Welcome to Acme, Ada",
    play: async (page) => {
      await page.getByRole("tab", { name: "HTML output" }).click();
      await page.locator(".view-lines").first().waitFor();
    },
  }),
  s("template-versions", "/messaging/templates/welcome?tab=versions", templateOps),
  s("in-app", "/messaging/in-app", inAppOps),
  s("in-app-modal", "/messaging/in-app/upgrade-modal", inAppOps),
  s("in-app-banner", "/messaging/in-app/maintenance-banner", inAppOps),
  s("deliveries", "/messaging/deliveries", deliveryOps),
  s("suppressions", "/messaging/deliveries?tab=suppressions", deliveryOps),
  s("links", "/messaging/links", linkOps),
  s("links-new", "/messaging/links", linkOps, {
    click: "New link",
    steps: [
      { fill: "Destination", value: "https://acme.dev/pricing?plan=pro" },
      { fill: "utm_source", value: "newsletter" },
      { fill: "utm_campaign", value: "spring" },
    ],
  }),
  s("link-domains", "/messaging/links", linkOps, { click: "Link settings" }),
  s("link", "/messaging/links", linkOps, {
    play: async (page) => {
      await page.getByText("Spring campaign hero").click();
      await page.getByRole("dialog").getByText("Filtered").waitFor();
    },
  }),
  s("link-filters", "/messaging/links", linkOps, {
    click: "Link settings",
    play: async (page) => {
      await page.getByRole("tab", { name: "Click filters" }).click();
      await page
        .getByRole("textbox", { name: "User agent", exact: true })
        .fill("Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; GPTBot/1.2)");
      await page.getByText("Not counted").waitFor();
    },
  }),
  s("referrals", "/messaging/links?tab=referrals", linkOps),
  s("crm-syncs", "/messaging/crm", crmOps),
  s("crm-destinations", "/messaging/crm?tab=destinations", crmOps),
  s("crm-sync", "/messaging/crm/asy_lapsed", crmOps),
  s("preferences", "/messaging/preferences", prefOps),
  s("offers", "/offers", offerOps),
  s("offer", "/offers/ofr_winback", offerOps, { waitFor: "journey" }),
  s("attribution", "/attribution?goal=subscription_started", attributionOps),
  s("campaigns", "/attribution/campaigns?goal=subscription_started", attributionOps),
  s("landing-pages", "/attribution/landing-pages", attributionOps),
  s("explorer", "/attribution/explorer?goal=subscription_started", explorerShotOps, {
    widths: [1280, 1024, 768],
  }),
  s(
    "explorer-value",
    "/attribution/explorer?goal=subscription_started&metric=value",
    explorerShotOps,
  ),
  s(
    "explorer-paths",
    "/attribution/explorer?goal=subscription_started&view=paths",
    explorerShotOps,
    {
      widths: [1280, 1024, 768],
    },
  ),
  s("ad-spend", "/attribution/spend?compare=previous", adSpendOps),
  s("ad-spend-sources", "/attribution/spend/sources", adSpendOps),
  s("ad-spend-mapping", "/attribution/spend/mapping", adSpendOps),
  s("ad-spend-map-new", "/attribution/spend/mapping", adSpendOps, { click: "New map" }),
  s("ad-spend-settings", "/attribution/spend/settings", adSpendOps),
  s("ad-spend-audit", "/attribution/spend/audit", adSpendOps),
  s("ad-spend-audit-batch", "/attribution/spend/audit", adSpendOps, {
    click: "Review 2 safe changes",
  }),
];
