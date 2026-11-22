// Fixtures of the users / events / cohorts page tests (#100).
import type { OpInput, OpName } from "@/lib/api";
import { env, me, mockApi, org, project, signedIn } from "./api";

const READ = [
  "events:read",
  "users:read",
  "cohorts:read",
  "flags:read",
  "computed:read",
  "experiments:read",
];
export const WRITE = [
  ...READ,
  "events:write",
  "users:write",
  "cohorts:write",
  "flags:write",
  "computed:write",
];

/** A signed-in member of acme/app/production with `perms`, and these Op handlers. */
export function dataApi(
  ops: Partial<Record<OpName, (input: OpInput) => unknown>>,
  perms: string[] = READ,
) {
  const m = me({
    orgs: [org("acme", [project("app", [env("production", "production")], perms)])],
  });
  return mockApi({ requests: signedIn(m), ops });
}

export const ada = {
  user_id: "usr_ada",
  app_user_id: "u-ada",
  first_seen: "2026-03-01T10:00:00.000Z",
  last_seen: "2026-03-04T10:00:00.000Z",
  event_count: 12,
  country: "DE",
  os: "iOS",
  app_version: "2.1.0",
  properties: { email: "ada@example.com", plan: "pro" },
};

export const adaProfile = {
  ...ada,
  initial_referring_domain: "news.example.com",
  initial_utm_source: null,
  merged_ids: [
    {
      user_id: "usr_anon",
      distinct_id: "anon-2",
      reason: "identify",
      merged_at: "2026-03-01T10:05:00.000Z",
    },
  ],
  distinct_ids: [
    {
      distinct_id: "u-ada",
      first_seen: "2026-03-01T10:05:00.000Z",
      last_seen: "2026-03-04T10:00:00.000Z",
      event_count: 10,
    },
  ],
};

export const checkout = {
  uuid: "0190f6a0-1111-7000-8000-000000000001",
  event: "checkout",
  ts: "2026-03-04T10:00:00.000Z",
  distinct_id: "u-ada",
  user_id: "usr_ada",
  session_id: "0190f6a0-2222-7000-8000-000000000001",
  properties: { plan: "pro", amount: 42 },
  os: "iOS",
  country: "DE",
  is_bot: false,
};

/** The inputs every call of `name` got. */
export function inputs(api: { calls: { name: string; input: unknown }[] }, name: string) {
  return api.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);
}
