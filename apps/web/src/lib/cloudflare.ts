// Settings → Integrations → Cloudflare (28 §8, #588): the shapes of the `cloudflare*` Ops and the pure helpers of the
// connect dialog and its pages. Tested in cloudflare.test.ts.
import type { Schemas } from "@ket/api";
import type { Out } from "@/lib/scripts";

export type Destination = Schemas["CloudflareDestination"];
export type Job = Schemas["CloudflareLogpushJob"];
export type Status = Out<"cloudflare.status">;
export type Connection = NonNullable<Status["connection"]>;
export type TokenCheck = Out<"cloudflare.token_check">;
export type Worker = NonNullable<Out<"cloudflare_workers.list">["workers"]>[number];
export type ExportResult = NonNullable<Out<"cloudflare_workers.enable">["workers"]>[number];
export type Zone = NonNullable<Out<"cloudflare_zones.list">["zones"]>[number];
export type Streams = Out<"cloudflare_metrics.streams">;
export type Tracked = NonNullable<Streams["workers"]>[number];

export const SIGNALS = ["traces", "logs"] as const;
export type Signal = (typeof SIGNALS)[number];

/** What each part of Ket needs of a token, in the order Cloudflare's token page asks (28 §8.3). */
export const PERMISSIONS = [
  { feature: "destinations", permission: "Account · Workers Observability · Edit" },
  { feature: "workers", permission: "Account · Workers Scripts · Edit" },
  { feature: "metrics", permission: "Account · Account Analytics · Read" },
  { feature: "logpush", permission: "Account · Logs · Edit" },
  { feature: "zone_logpush", permission: "Zone · Logs · Edit" },
  { feature: "zones", permission: "Zone · Zone · Read" },
] as const;

/** The features of `cloudflare.token_check`'s `can`, one row per part of Ket: its read, and its write if it has one. */
export const CAN = [
  ["destinations", "destinations_read", "destinations_write"],
  ["workers", "scripts_read", "scripts_write"],
  ["metrics", "analytics_read", null],
  ["logpush", "logpush_read", "logpush_write"],
  ["zone_logpush", "zone_logpush_read", "zone_logpush_write"],
] as const;

type Can = NonNullable<TokenCheck["can"]>;
export type CanState = "yes" | "no" | "unknown";

/** A write is never tried, so what the read allows is all that is known of it. */
export function canState(can: Can | undefined, [, read, write]: (typeof CAN)[number]): CanState {
  if (can?.[read] === false || (write && can?.[write] === false)) return "no";
  return can?.[read] === true ? "yes" : "unknown";
}

type Scope = "account" | "zone";

/** The Logpush datasets Ket stores and where a job can read them, its usual place first (server: logpush_datasets.json). */
export const DATASETS: Record<string, readonly Scope[]> = {
  http_requests: ["zone", "account"],
  workers_trace_events: ["account"],
  firewall_events: ["zone", "account"],
  audit_logs_v2: ["account"],
  nel_reports: ["zone"],
  ai_gateway_events: ["account"],
  zaraz_events: ["zone"],
  dns_logs: ["zone"],
  page_shield_events: ["zone"],
  spectrum_events: ["zone"],
  websocket_analytics: ["zone", "account"],
  account_abuse_protection_events: ["zone", "account"],
  access_requests: ["account"],
  audit_logs: ["account"],
  biso_user_actions: ["account"],
  casb_findings: ["account"],
  device_posture_results: ["account"],
  dex_application_tests: ["account"],
  dex_device_state_events: ["account"],
  dns_firewall_logs: ["account"],
  email_security_alerts: ["account"],
  email_security_post_delivery_events: ["account"],
  gateway_dns: ["account"],
  gateway_http: ["account"],
  gateway_network: ["account"],
  ipsec_logs: ["account"],
  magic_bgp_logs: ["account"],
  magic_ids_detections: ["account"],
  mcp_portal_logs: ["account"],
  mnm_flow_logs: ["account"],
  network_analytics_logs: ["account"],
  sinkhole_http_logs: ["account"],
  ssh_logs: ["account"],
  turnstile_events: ["account"],
  warp_config_changes: ["account"],
  warp_toggle_changes: ["account"],
  zero_trust_network_sessions: ["account"],
  zero_trust_risk_events: ["account"],
};
/** Shown as checkboxes; the rest wait in a picker. */
export const MAIN_DATASETS = [
  "http_requests",
  "workers_trace_events",
  "firewall_events",
  "audit_logs_v2",
  "nel_reports",
] as const;
export const defaultScope = (dataset: string): Scope => DATASETS[dataset]?.[0] ?? "account";

/** Cased names of the datasets whose words are not plain ones. */
const WORDS: Record<string, string> = {
  http: "HTTP",
  ai: "AI",
  nel: "NEL",
  dns: "DNS",
  casb: "CASB",
  dex: "DEX",
  biso: "BISO",
  ipsec: "IPsec",
  bgp: "BGP",
  ids: "IDS",
  mcp: "MCP",
  mnm: "MNM",
  ssh: "SSH",
  warp: "WARP",
  websocket: "WebSocket",
  zaraz: "Zaraz",
  turnstile: "Turnstile",
  spectrum: "Spectrum",
  v2: "v2",
};
/** `workers_trace_events` as "Workers trace events". */
export function datasetLabel(dataset: string): string {
  const words = dataset.split("_").map((w) => WORDS[w] ?? w);
  const s = words.join(" ");
  return s.charAt(0).toUpperCase() + s.slice(1);
}

export interface JobPlan {
  dataset: string;
  scope: Scope;
  scope_id: string;
  /** the zone's domain or the account, as the list names it */
  place: string;
}

/** One job per dataset and place: a zone dataset once per picked zone, an account one once per picked account. */
export function planJobs(
  datasets: readonly string[],
  zones: readonly Zone[],
  accounts: readonly { id: string; name?: string | null }[],
): JobPlan[] {
  return datasets.flatMap((dataset): JobPlan[] => {
    const scope = defaultScope(dataset);
    return scope === "zone"
      ? zones.map((z) => ({ dataset, scope, scope_id: z.id ?? "", place: z.name ?? z.id ?? "" }))
      : accounts.map((a) => ({ dataset, scope, scope_id: a.id, place: a.name || a.id }));
  });
}

/** The plans no job of the environment covers yet: running the dialog twice makes nothing twice. */
export const newPlans = (plans: readonly JobPlan[], jobs: readonly Job[]) =>
  plans.filter(
    (p) =>
      !jobs.some(
        (j) => j.dataset === p.dataset && j.scope === p.scope && j.scope_id === p.scope_id,
      ),
  );

/** `waiting`: nothing arrived; `reached`: Cloudflare's test came; `receiving`: telemetry is stored. */
export function arrival(d: Pick<Destination, "verified_at" | "last_delivery_at"> | undefined) {
  if (d?.last_delivery_at) return "receiving" as const;
  return d?.verified_at ? ("reached" as const) : ("waiting" as const);
}

/** `items` in groups of at most `size` (Cloudflare changes take 50 Workers a call). */
export const chunks = <T>(items: readonly T[], size: number): T[][] =>
  Array.from({ length: Math.ceil(items.length / size) }, (_, i) =>
    items.slice(i * size, (i + 1) * size),
  );

/** A Worker's key: two accounts of one connection can have the same script name. */
export const workerKey = (w: { account_id?: string; script?: string }) =>
  `${w.account_id ?? ""}/${w.script ?? ""}`;

/**
 * The guide's Wrangler lines with the names of `destinations`: without an id it answers with the environment's newest
 * destination of each signal, which need not be the ones at hand.
 */
export function wranglerFor(
  guide: Out<"cloudflare_destinations.guide">,
  format: "toml" | "jsonc",
  destinations: readonly Pick<Destination, "name" | "signal">[],
): string {
  let text = (format === "toml" ? guide.wrangler_toml : guide.wrangler_jsonc) ?? "";
  for (const card of guide.destinations ?? []) {
    const own = destinations.find((d) => d.signal === card.signal)?.name;
    if (own && own !== card.name) text = text.replaceAll(`"${card.name}"`, `"${own}"`);
  }
  return text.trimEnd();
}
