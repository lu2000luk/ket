// Instance → Docs (#612, 30 §14.6) against the mocked API client: the agent source choices (unset targets hidden),
// Test and save, the bundle actions (Refresh now, Activate, Delete), the agent's docs citations and the help menu link.
import { screen, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { docsCitations } from "@/components/agent/parts";
import { choiceOf, docsChoices, docsField, settingOf } from "@/components/settings/docs";
import type { OpName } from "@/lib/api";
import { me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const admin = () =>
  me({
    orgs: [
      {
        ...org("acme", [project("app", [], ["projects:read"])], "owner"),
        permissions: ["instance:admin"],
      },
    ],
  });

type Handler = (input: Record<string, unknown>) => unknown;
const api = (ops: Partial<Record<OpName, Handler>>, instance: Record<string, unknown> = {}) => {
  const requests = signedIn(admin());
  return mockApi({
    requests: {
      ...requests,
      "GET /instance": () => ({ ...requests["GET /instance"](), ...instance }),
    },
    ops,
  });
};
const opCalls = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.kind === "op" && c.name === name).map((c) => c.input);

// the source section's own controls (the settings form below has its own Save)
const sourceBox = () =>
  within(screen.getByRole("group", { name: "Agent docs source" }).parentElement as HTMLElement);

const bundle = (id: string, status: string, commit = `${id}000000000000`) => ({
  id,
  version: "1.0",
  commit,
  built_at: "2026-12-10T09:00:00Z",
  bytes: 4_812_334,
  file_count: 1412,
  status,
  error: null,
});

const SITE = {
  upstream: "http://ket-docs:3000",
  upstream_healthy: true,
  upstream_latency_ms: 4,
  public_url: "https://docs.example.com",
  url: "https://ket.example.com/docs",
};

const status = (over: Record<string, unknown> = {}) => ({
  local: { source: "bundle", bundle_id: "dcb_a", version: "1.0", files: 1412, nodes: [] },
  remote: {
    configured: true,
    setting: "instance",
    url: "http://ket-docs:3000/docs/mcp",
    version: "1.0",
    latency_ms: 12,
    last_check_at: "2026-12-11T10:02:11Z",
    error: null,
    breaker: "closed",
  },
  site: SITE,
  auto_refresh: { mode: "off", source_url: "http://ket-docs:3000/docs/bundles" },
  ...over,
});

const settings = (mcp: string | null) => ({
  restart_allowed: false,
  settings: [
    { key: "docs_mcp", env_var: "KET_DOCS_MCP", type: "string", value: mcp, source: "instance" },
    {
      key: "docs_auto_refresh",
      env_var: "KET_DOCS_AUTO_REFRESH",
      type: "enum",
      options: ["off", "daily", "weekly"],
      value: "off",
      source: "default",
    },
  ],
});

describe("docs source choices", () => {
  it("hides the docs container and the public site when they are unset", () => {
    expect(docsChoices({})).toEqual(["bundled", "custom"]);
    expect(docsChoices({ upstream: "http://d:3000" })).toEqual(["bundled", "instance", "custom"]);
    expect(docsChoices(SITE)).toEqual(["bundled", "instance", "public", "custom"]);
  });

  it("maps KET_DOCS_MCP to a choice and back", () => {
    expect(choiceOf(null)).toBe("bundled");
    expect(choiceOf("")).toBe("bundled");
    expect(choiceOf("instance")).toBe("instance");
    expect(choiceOf("public")).toBe("public");
    expect(choiceOf("https://x.example/mcp")).toBe("custom");
    expect(settingOf("bundled", "ignored")).toBeNull();
    expect(settingOf("public", "")).toBe("public");
    expect(settingOf("custom", " https://x.example/mcp ")).toBe("https://x.example/mcp");
  });
});

describe("docs settings fields", () => {
  it("labels refresh modes and shows a hint only when env-set", () => {
    const base = {
      key: "docs_auto_refresh",
      env_var: "KET_DOCS_AUTO_REFRESH",
      type: "enum" as const,
      options: ["off", "daily", "weekly"],
      value: "off",
      source: "default" as const,
    };
    const f = docsField(base);
    expect(f.options?.map((o) => o.label)).toEqual(["Off", "Daily", "Weekly"]);
    expect(f.help).toBeUndefined();
    expect(docsField({ ...base, source: "env" as const }).help).toContain("KET_DOCS_AUTO_REFRESH");
  });
});

describe("/admin/docs", () => {
  it("hides Refresh now without a bundle source and shows why a bundle failed", async () => {
    const a = api({
      "docs.status": () => status({ auto_refresh: { mode: "daily", source_url: null } }),
      "instance_settings.get": () => settings(null),
      "docs.bundles_list": () => ({
        bundles: [{ ...bundle("dcb_f", "failed"), error: "index.json: HTTP 404" }],
        next: null,
      }),
    });
    const r = renderRoute("/admin/docs", { api: a });
    await r.findByRole("table", { name: "Bundles" });
    expect(await r.findByText("index.json: HTTP 404")).toBeTruthy();
    expect(r.queryByRole("button", { name: "Refresh now" })).toBeNull();
    expect(r.queryByText("Refreshes daily")).toBeNull();
  });

  it("shows only the choices that apply; tests and saves a custom URL", async () => {
    const a = api({
      "docs.status": () =>
        status({
          site: { upstream: null, public_url: null, url: null },
          remote: { configured: false, breaker: "closed" },
        }),
      "instance_settings.get": () => settings(null),
      "instance_settings.update": () => settings("https://x.example/mcp"),
      "docs.bundles_list": () => ({ bundles: [], next: null }),
      "docs.mcp_test": () => ({
        url: "https://x.example/mcp",
        ok: true,
        protocol_version: "2026-07-28",
        server: "ket-docs",
        version: "1.0",
        tools: ["docs_search", "docs_read"],
        latency_ms: 84,
      }),
    });
    const r = renderRoute("/admin/docs", { api: a });
    const source = await r.findByRole("group", { name: "Agent docs source" });
    expect(within(source).getByRole("button", { name: "Bundled" })).toBeTruthy();
    expect(within(source).queryByRole("button", { name: "This instance's docs site" })).toBeNull();
    expect(within(source).queryByRole("button", { name: "Public docs site" })).toBeNull();
    // no site section without a docs container or public site
    expect(r.queryByText("Docs site")).toBeNull();
    // bundled is current: nothing to test or save
    expect(r.queryByRole("button", { name: "Test" })).toBeNull();

    await r.user.click(within(source).getByRole("button", { name: "Custom URL" }));
    await r.user.type(r.getByLabelText("Docs MCP URL"), "https://x.example/mcp");
    await r.user.click(r.getByRole("button", { name: "Test" }));
    expect(await r.findByText("Connected")).toBeTruthy();
    expect(opCalls(a, "docs.mcp_test")).toEqual([
      { org_id: "org_acme", url: "https://x.example/mcp" },
    ]);
    await r.user.click(sourceBox().getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "instance_settings.update")).toEqual([
        { org_id: "org_acme", docs_mcp: "https://x.example/mcp" },
      ]),
    );
  });

  it("goes back to the bundled docs by clearing the setting", async () => {
    const a = api({
      "docs.status": () => status(),
      "instance_settings.get": () => settings("instance"),
      "instance_settings.update": () => settings(null),
      "docs.bundles_list": () => ({ bundles: [], next: null }),
    });
    const r = renderRoute("/admin/docs", { api: a });
    expect(await r.findByText("http://ket-docs:3000/docs/mcp")).toBeTruthy();
    expect(r.getByRole("button", { name: "Public docs site" })).toBeTruthy();
    expect(r.getByRole("link", { name: "Open" }).getAttribute("href")).toBe(SITE.url);
    await r.user.click(r.getByRole("button", { name: "Bundled" }));
    await r.user.click(sourceBox().getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(opCalls(a, "instance_settings.update")).toEqual([
        { org_id: "org_acme", docs_mcp: null },
      ]),
    );
  });

  it("refreshes, activates and deletes bundles through the Ops", async () => {
    const a = api({
      "docs.status": () => status(),
      "instance_settings.get": () => settings(null),
      "docs.bundles_list": () => ({
        bundles: [bundle("dcb_a", "active"), bundle("dcb_b", "ready")],
        next: null,
      }),
      "docs.refresh": () => ({ skipped: true, bundle: bundle("dcb_a", "active") }),
      "docs.activate": () => ({ active: null, previous: "dcb_a" }),
      "docs.bundles_delete": () => bundle("dcb_b", "ready"),
    });
    const r = renderRoute("/admin/docs", { api: a });
    const table = await r.findByRole("table", { name: "Bundles" });
    await within(table).findByText("dcb_b0000000");
    // the active bundle has no actions: neither activate nor delete applies
    expect(within(table).queryByRole("button", { name: "Actions for dcb_a0000000" })).toBeNull();

    await r.user.click(r.getByRole("button", { name: "Refresh now" }));
    expect(await r.findByText("Already up to date.")).toBeTruthy();
    expect(opCalls(a, "docs.refresh")).toEqual([{ org_id: "org_acme" }]);

    await r.user.click(within(table).getByRole("button", { name: "Actions for dcb_b0000000" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Activate" }));
    await waitFor(() =>
      expect(opCalls(a, "docs.activate")).toEqual([{ org_id: "org_acme", bundle_id: "dcb_b" }]),
    );

    await r.user.click(within(table).getByRole("button", { name: "Actions for Bundled" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Activate" }));
    await waitFor(() => expect(opCalls(a, "docs.activate")).toHaveLength(2));
    expect(opCalls(a, "docs.activate")[1]).toEqual({ org_id: "org_acme", bundle_id: "bundled" });

    await r.user.click(within(table).getByRole("button", { name: "Actions for dcb_b0000000" }));
    await r.user.click(await r.findByRole("menuitem", { name: "Delete bundle" }));
    const dialog = await r.findByRole("alertdialog");
    await r.user.click(within(dialog).getByRole("button", { name: "Delete bundle" }));
    await waitFor(() =>
      expect(opCalls(a, "docs.bundles_delete")).toEqual([
        { org_id: "org_acme", bundle_id: "dcb_b" },
      ]),
    );
  });

  it("links the docs site from the help menu when the instance names one", async () => {
    const a = api(
      {
        "docs.status": () => status(),
        "instance_settings.get": () => settings(null),
        "docs.bundles_list": () => ({ bundles: [], next: null }),
      },
      { docs_url: "https://ket.example.com/docs/", source_url: "https://example.com/ket" },
    );
    const r = renderRoute("/admin/docs", { api: a });
    await r.findByRole("table", { name: "Bundles" });
    await r.user.click(r.getByRole("button", { name: "Help and docs" }));
    const link = await r.findByRole("menuitem", { name: "Documentation" });
    expect(link.getAttribute("href")).toBe("https://ket.example.com/docs/");
  });
});

describe("docs citations (30 §14.2)", () => {
  const wrap = (v: unknown) => `<untrusted source="docs">${JSON.stringify(v)}</untrusted>`;

  it("links the site page when the answer has one, else the raw page", () => {
    expect(
      docsCitations(
        "docs.read",
        JSON.stringify({
          path: "guides/flags.md",
          title: "Flags",
          url: "https://ket.example.com/docs/guides/flags",
        }),
      ),
    ).toEqual([{ title: "Flags", href: "https://ket.example.com/docs/guides/flags" }]);
    expect(docsCitations("docs.read", JSON.stringify({ path: "guides/flags.md" }))).toEqual([
      { title: "guides/flags.md", href: "/docs/guides/flags.md" },
    ]);
  });

  it("drops unsafe URLs and paths from untrusted answers, dedupes and caps at 5", () => {
    const results = [
      { path: "a.md", title: "A", url: "javascript:alert(1)" },
      { path: "../etc/passwd", title: "B" },
      { path: "c.md", title: "C", url: "https://docs.example.com/c" },
      { path: "c.md", title: "C again", url: "https://docs.example.com/c" },
      ...["d", "e", "f", "g", "h"].map((p) => ({ path: `${p}.md`, title: p.toUpperCase() })),
    ];
    const out = docsCitations("docs.search", wrap({ results }));
    expect(out.map((c) => c.href)).toEqual([
      "/docs/a.md",
      "https://docs.example.com/c",
      "/docs/d.md",
      "/docs/e.md",
      "/docs/f.md",
    ]);
    expect(docsCitations("flags.list", wrap({ results }))).toEqual([]);
  });
});
