// Writes server/priv/cloudflare/logpush_datasets.json (28 §11): the Logpush datasets Ket takes with their fields, read
// from Cloudflare's published field lists, and how Ket.Cloudflare.Logpush.Mapper turns a record into a log. Run by hand
// when Cloudflare changes a dataset, then review the diff: `node scripts/cloudflare/logpush-datasets.mjs`. The server
// only reads the committed file, which Ket.Cloudflare.LogpushTest checks.
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const BASE = "https://developers.cloudflare.com/logs/logpush/logpush-job/datasets";
const OUT = fileURLToPath(
  new URL("../../server/priv/cloudflare/logpush_datasets.json", import.meta.url),
);

// this dataset holds the secrets it matched
const SKIP = ["dlp_forensic_copies"];

// Fields Ket never stores or asks for: request and response bodies, tokens, cookies, raw headers, captured content
const SECRET =
  /^(ResourceRequest|ResourceResponse|ActorTokenDetails|NewValue|OldValue|Cookies|Body|Username|Password|AWSVPCFlowJSON|(Upload|Download)MatchedDlpProfileEntries|.*(Query|Payload|Headers|RequestBody|ResponseBody))$/;

// fields: exactly these instead of all but SECRET; time: the record's timestamp field; summary: the fields of the
// log's body; severity: of every record
const TABLE = {
  workers_trace_events: { map: "workers", time: "EventTimestampMs" },
  http_requests: { map: "edge", time: "EdgeStartTimestamp" },
  // the mapper reads the event and the client id out of Body and leaves its cookies and addresses
  zaraz_events: {
    map: "zaraz",
    time: "TimestampStart",
    fields: ["Body", "EventType", "TimestampStart"],
  },
  ai_gateway_events: {
    map: "ai_gateway",
    service: "cloudflare-ai-gateway",
    summary: ["Provider", "Model", "StatusCode"],
  },
  firewall_events: {
    map: "firewall",
    service: "cloudflare-security",
    summary: ["Action", "Source", "ClientRequestMethod", "ClientRequestHost", "ClientRequestPath"],
  },
  audit_logs_v2: {
    map: "audit",
    service: "cloudflare-audit",
    time: "ActionTimestamp",
    summary: ["ActionType", "ResourceProduct", "ResourceType", "ResourceID", "ActionResult"],
  },
  audit_logs: {
    map: "audit",
    service: "cloudflare-audit",
    time: "When",
    summary: ["ActionType", "ResourceType", "ResourceID"],
  },
  nel_reports: {
    service: "cloudflare-nel",
    severity: "warn",
    summary: ["Phase", "Type", "ClientIPCountry", "LastKnownGoodColoCode"],
  },
  dns_logs: { summary: ["QueryName", "ResponseCode"] },
  dns_firewall_logs: { summary: ["QueryName", "ClientResponseCode", "ResponseReason"] },
  page_shield_events: { severity: "warn", summary: ["Action", "CSPDirective", "URLHost", "Host"] },
  spectrum_events: { summary: ["Event", "Application", "Status"] },
  websocket_analytics: {
    time: "EdgeStartTimestamp",
    summary: [
      "ClientRequestHost",
      "ClientRequestPath",
      "ConnectionCloseSource",
      "ConnectionCloseReason",
    ],
  },
  access_requests: { summary: ["Action", "AppDomain", "Allowed"] },
  account_abuse_protection_events: { summary: ["EventType", "AuthenticationStatus", "Host"] },
  casb_findings: {
    severity: "warn",
    summary: ["FindingTypeSeverity", "FindingTypeDisplayName", "IntegrationDisplayName"],
  },
  gateway_dns: { summary: ["ResolverDecision", "QueryName", "PolicyName"] },
  gateway_http: { summary: ["Action", "HTTPMethod", "HTTPHost", "HTTPStatusCode"] },
  gateway_network: { summary: ["Action", "TransportProtocol", "SNI", "DestinationPort"] },
  network_analytics_logs: {
    summary: ["Outcome", "IPProtocolName", "DestinationPort", "MitigationReason"],
  },
  biso_user_actions: { summary: ["Type", "Decision", "DomainName"] },
  device_posture_results: {
    summary: ["PostureCheckName", "PostureCheckType", "PostureEvaluatedResult", "DeviceName"],
  },
  dex_application_tests: {
    summary: ["TestType", "HTTPMethod", "HTTPStatusCode", "TracerouteStatus"],
  },
  dex_device_state_events: { summary: ["Status", "Mode", "ClientPlatform", "ConnectionType"] },
  email_security_alerts: {
    severity: "warn",
    summary: ["FinalDisposition", "AlertReasons", "ThreatCategories"],
  },
  email_security_post_delivery_events: { summary: ["Operation", "Status", "FinalDisposition"] },
  ipsec_logs: { summary: ["Message"] },
  magic_bgp_logs: { summary: ["EventKind", "Direction", "TunnelName"] },
  magic_ids_detections: {
    severity: "warn",
    summary: ["Action", "SignatureMessage", "Protocol", "DestinationPort"],
  },
  mcp_portal_logs: { summary: ["Method", "ToolCallName", "PromptGetName", "Error"] },
  mnm_flow_logs: { summary: ["Protocol", "DestinationPort", "TcpFlags"] },
  sinkhole_http_logs: { severity: "warn", summary: ["Method", "Host"] },
  ssh_logs: { summary: ["ProgramType", "DestinationHost", "Error"] },
  turnstile_events: { summary: ["EventType", "Action", "Hostname"] },
  warp_config_changes: { summary: ["Hostname", "ConfigNameFrom", "ConfigNameTo"] },
  warp_toggle_changes: { summary: ["Hostname", "Toggled"] },
  zero_trust_risk_events: { severity: "warn", summary: ["RiskLevel", "BehaviorID"] },
  zero_trust_network_sessions: {
    time: "SessionStartTime",
    summary: ["Protocol", "SNI", "ConnectionCloseReason"],
  },
};

const page = async (path) => {
  const r = await fetch(`${BASE}/${path}/index.md`);
  if (!r.ok) throw new Error(`${BASE}/${path}/index.md answered ${r.status}`);
  return r.text();
};

// A dataset without an entry in TABLE is new at Cloudflare: its logs have only the dataset's name as text until it gets one
const datasets = {};
for (const scope of ["zone", "account"]) {
  const names = new Set(
    [...(await page(scope)).matchAll(new RegExp(`datasets/${scope}/([a-z0-9_]+)/`, "g"))].map(
      (m) => m[1],
    ),
  );
  for (const name of names) {
    if (SKIP.includes(name)) continue;
    if (datasets[name]) {
      datasets[name].scopes.push(scope);
      continue;
    }
    const text = await page(`${scope}/${name}`);
    const all = [...text.matchAll(/^## (\w+)\s*\n+Type: `([^`]+)`/gm)].map((m) => m[1]);
    const t = TABLE[name] ?? {};
    const fields = t.fields?.filter((f) => all.includes(f)) ?? all.filter((f) => !SECRET.test(f));
    const time =
      t.time ??
      fields.find((f) => /^(Timestamp|Datetime|DateTime)$/.test(f)) ??
      fields.find((f) => /(Timestamp|At|Time)$/.test(f));
    const summary = t.summary ?? [];
    if (!time || !fields.includes(time))
      throw new Error(`${name}: no time field in ${fields.join(" ")}`);
    const gone = summary.filter((f) => !fields.includes(f));
    if (gone.length) throw new Error(`${name}: Cloudflare no longer lists ${gone.join(", ")}`);
    datasets[name] = {
      scopes: [scope],
      map: t.map ?? "generic",
      service: t.service ?? `cloudflare-${name}`,
      time,
      severity: t.severity ?? "info",
      summary,
      fields,
    };
  }
}

const sorted = Object.fromEntries(Object.entries(datasets).sort(([a], [b]) => (a < b ? -1 : 1)));
const body = Object.entries(sorted)
  .map(([k, v]) => `    ${JSON.stringify(k)}: ${JSON.stringify(v)}`)
  .join(",\n");
writeFileSync(
  OUT,
  `{\n  "source": "${BASE}/",\n  "read_at": "${new Date().toISOString().slice(0, 10)}",\n  "datasets": {\n${body}\n  }\n}\n`,
);
console.log(`${Object.keys(sorted).length} datasets`);
