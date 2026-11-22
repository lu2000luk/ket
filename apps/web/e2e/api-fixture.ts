// Answers /api/v1 in the browser for the static SPA server (no Elixir): a signed-in member of acme/app with
// production + staging, event volume, and a problem+json 404 for everything else.
import type { Page } from "@playwright/test";

const env = (slug: string, kind: string) => ({
  id: `env_${slug}`,
  slug,
  name: slug[0].toUpperCase() + slug.slice(1),
  kind,
});
const perms = [
  "insights:read",
  "events:read",
  "flags:read",
  "flags:write",
  "scripts:read",
  "users:read",
  "cohorts:read",
];

export const ME = {
  member: { id: "mem_1", email: "ada@example.com", name: "Ada" },
  orgs: [
    {
      id: "org_acme",
      slug: "acme",
      name: "Acme",
      role: "owner",
      permissions: perms,
      projects: ["app", "web"].map((p) => ({
        id: `prj_${p}`,
        slug: p,
        name: p.toUpperCase(),
        timezone: "UTC",
        role: null,
        permissions: perms,
        environments: [
          env("production", "production"),
          env("staging", "staging"),
          env("prod", "production"),
        ],
      })),
    },
  ],
  csrf_token: "csrf",
  session: { id: "mss_1", expires_at: "2099-01-01T00:00:00Z", sudo_until: null },
  features: {},
};

export async function mockApi(page: Page, opts: { signedIn?: boolean } = {}) {
  const json = (status: number, body: unknown, type = "application/json") => ({
    status,
    contentType: type,
    body: JSON.stringify(body),
  });
  const problem = (status: number, code: string) =>
    json(
      status,
      { type: `urn:ket:error:${code}`, title: code, status, code, details: {} },
      "application/problem+json",
    );
  await page.route("**/api/v1/**", (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path === "/api/v1/instance")
      return route.fulfill(
        json(200, {
          version: "0.1.0",
          auth_methods: ["password"],
          setup_required: false,
          source_url: null,
        }),
      );
    if (path === "/api/v1/me")
      return route.fulfill(
        opts.signedIn === false ? problem(401, "unauthenticated") : json(200, ME),
      );
    // the script editor (#101): script abc123 with an empty directory on its env branch
    if (path === "/api/v1/projects/prj_web/scripts/abc123")
      return route.fulfill(
        json(200, { id: "scr_abc123", slug: "abc123", name: "abc123", runtime: "js", live: [] }),
      );
    if (path === "/api/v1/projects/prj_web/git/refs")
      return route.fulfill(json(200, { refs: [], next: null }));
    if (path === "/api/v1/projects/prj_web/script-types")
      return route.fulfill(json(200, { api_version: "2026-11", env_d_ts: "", counts: {} }));
    if (path.endsWith("/events/volume"))
      return route.fulfill(
        json(200, { rows: [{ event: "$pageview", count: 10, users: 3, bucket: null }] }),
      );
    return route.fulfill(problem(404, "not_found"));
  });
}
