// Shapes of the Ket-to-Ket Ops (21 §8, server/lib/ket/ops/peering) as the sharing and peer screens read them.
import { type MessageKey, t } from "@/lib/i18n";
import type { MeOrg } from "@/lib/session";

export const DATA_KINDS = [
  "events",
  "users",
  "sessions",
  "traces",
  "logs",
  "metrics",
  "request_traces",
  "ai_requests",
  "crashes",
  "feedback",
  "insights",
  "flags",
  "cohorts",
  "computed",
] as const;
/** the kinds that have rows, so a row filter */
export const ROW_KINDS: readonly string[] = DATA_KINDS.slice(0, 10);
/** the kinds `ket_shares.preview` can test a filter on */
export const SAMPLED = ["events", "traces", "logs", "metrics"];
export const PUSH_KINDS = ["events", "traces", "logs", "metrics", "alerts"] as const;

export type Scoped = "*" | string[];
export type Limits = {
  requests_per_min: number;
  concurrent_queries: number;
  export_rows_per_min: number;
  push_events_per_s: number;
};
export type Push = Record<string, { env_id: string; filter?: string }>;

export interface KetShare {
  id: string;
  org_id: string;
  name: string;
  description: string | null;
  status: "active" | "expired" | "revoked";
  projects: Scoped;
  envs: Scoped;
  data_kinds: string[];
  row_filters: Record<string, string>;
  mode: "read" | "read_write";
  ops: string[] | null;
  allow_destructive: boolean;
  push: Push;
  pii: "masked" | "raw";
  sql: boolean;
  limits: Limits;
  ip_allow: string[];
  expires_at: string | null;
  peer: {
    instance_id: string;
    name: string | null;
    ket_version: string | null;
    pinned_at: string | null;
    last_hello_at: string | null;
  } | null;
  key: { id: string; display_prefix: string; created_at: string; rotating: boolean } | null;
  last_used_at: string | null;
  revoked_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface WantedScope {
  projects: Scoped | null;
  envs: Scoped | null;
  data_kinds: string[] | null;
  mode: "read" | "read_write" | null;
  ops: string[] | null;
  push: string[] | null;
  duration_s: number | null;
}

export interface PeeringRequest {
  id: string;
  status: "pending" | "approved" | "claimed" | "rejected" | "expired";
  code: string;
  requester: {
    instance_id: string;
    name: string;
    url: string;
    ket_version: string | null;
    ip: string | null;
  };
  requested: WantedScope;
  reason: string | null;
  share_id: string | null;
  expires_at: string | null;
  decided_at: string | null;
  created_at: string;
}

export interface Pairing {
  id: string;
  status: "pending" | "connected" | "rejected" | "expired" | "failed";
  code: string;
  name: string;
  remote: { url: string; name: string | null; instance_id: string | null };
  requested: WantedScope;
  integration_id: string | null;
  error: string | null;
  expires_at: string | null;
  created_at: string;
}

export interface RemoteEnv {
  id: string;
  slug: string;
  name?: string;
  project_slug: string;
}

export interface Peer {
  integration_id: string;
  instance_id: string | null;
  name: string | null;
  ket_version: string | null;
  peering_protocol: number | null;
  api_version: string | null;
  analytics_backend: string | null;
  share: {
    data_kinds?: string[];
    filtered_kinds?: string[];
    mode?: "read" | "read_write";
    push?: string[] | Record<string, unknown>;
    pii?: "masked" | "raw";
    sql?: boolean;
    expires_at?: string | null;
  } | null;
  limits: Partial<Limits> | null;
  environments: RemoteEnv[];
  kinds_unsupported: string[];
  seen_instance_id: string | null;
  pinned_at: string | null;
  last_handshake_at: string | null;
  schemas_at: string | null;
  error_code: string | null;
  error: string | null;
}

export const kindName = (k: string) => t(`ks.kind.${k}` as MessageKey) ?? k;

/** Every environment of the org as picker options grouped by project; `projects` narrows it. */
export const envOptions = (org: MeOrg, projects?: Scoped) =>
  org.projects
    .filter((p) => !projects || projects === "*" || projects.includes(p.id))
    .flatMap((p) => p.environments.map((e) => ({ value: e.id, label: e.name, group: p.name })));

/** "All" or the names behind a list of project or environment ids. */
export function scopeNames(org: MeOrg, what: "projects" | "envs", v: Scoped): string {
  if (v === "*") return t(`ks.all_${what}`);
  const name = (id: string) => {
    if (what === "projects") return org.projects.find((p) => p.id === id)?.name ?? id;
    for (const p of org.projects) {
      const e = p.environments.find((x) => x.id === id);
      if (e) return `${p.name} / ${e.name}`;
    }
    return id;
  };
  return v.map(name).join(", ");
}
