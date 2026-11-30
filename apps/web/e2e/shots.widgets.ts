// Screenshot fixtures of the widget studio (`/settings/widgets`) and the Feedback settings page (area `widgets`).
import type { Shot } from "./shots.manifest";

const OPTIONS = [
  { value: "negative", label: "Negative", icon: "thumbs-down", score: 0 },
  { value: "neutral", label: "Neutral", icon: "😐", score: 0.5 },
  { value: "positive", label: "Positive", icon: "thumbs-up", score: 1 },
];
const effective = {
  sentiment_options: OPTIONS,
  kinds: ["bug", "idea", "praise", "question", "other"],
  email_field: true,
  screenshots: true,
  consent_text: null,
  ai_triage: false,
  ai_triage_daily_cap: 2000,
  cluster_threshold: 0.82,
  survey_cooldown_days: 14,
  look: null,
  version: "kq3ZcB0bLw8e1m2X",
};
const look = {
  scheme: "auto",
  accent: "#0f766e",
  radius: 12,
  trigger: { position: "bottom-right", icon: "💬", label: "Feedback" },
  strings: { en: { title: "Tell us what you think" } },
};
const settings = (i: Record<string, unknown>) =>
  i.env_id
    ? {
        project_id: "prj_app",
        env_id: "env_production",
        scope: "env",
        stored: { look },
        effective: { ...effective, look },
        source: "builtin",
      }
    : {
        project_id: "prj_app",
        env_id: null,
        scope: "project",
        stored: {},
        effective,
        source: "builtin",
      };
const ops = {
  "feedback_settings.get": settings,
  "consent_configs.get": {
    env_id: "env_production",
    mode: "auto",
    banner: {
      layout: "box",
      purposes: ["analytics", "marketing"],
      texts: {},
      default_locale: "en",
      links: { privacy_policy: "https://example.com/privacy" },
      show_only_opt_in: false,
      policy_version: null,
      reprompt_days: 365,
      version: "v1",
    },
  },
  "keys.list": {
    keys: [
      { id: "key_1", kind: "pk", name: "web", display_prefix: "ket_pk_4fQ2", revoked_at: null },
    ],
    next: null,
  },
};
const area = "widgets";
const base = "/acme/app/production/settings";

export const WIDGET_SHOTS: Shot[] = [
  { area, name: "studio-feedback", route: `${base}/widgets`, ops },
  { area, name: "studio-crash", route: `${base}/widgets?widget=crash`, ops },
  { area, name: "studio-banner", route: `${base}/widgets?widget=banner`, ops },
  { area, name: "studio-get-code", route: `${base}/widgets`, ops, click: "Get code" },
  { area, name: "feedback-settings", route: `${base}/feedback`, ops },
];
