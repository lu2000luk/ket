// Public links and embeds against a mocked API client (08 §2.14): the public page `/s/$token` (layout, tiles run
// through `shares.view` with the token and signed params, dead links), the Share dialog on a dashboard (create a
// signed embed, copy-once results, revoke) and `/:org/settings/shares`.
import { configure, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError, type OpName } from "@/lib/api";
import { iframeSnippet, isOrigin, limiter, parseOrigins } from "@/lib/shares";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

configure({ asyncUtilTimeout: 5000 });

const TOKEN = "ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa";
const at = "2026-11-22T10:00:00Z";

const trends = {
  kind: "trends",
  interval: "day",
  timezone: "UTC",
  series: [
    {
      series: 0,
      label: "signup",
      event: "signup",
      math: "total",
      breakdown: null,
      total: 300,
      data: [
        { bucket: "2026-11-21T00:00:00Z", ts: 1, value: 100 },
        { bucket: "2026-11-22T00:00:00Z", ts: 2, value: 200 },
      ],
    },
  ],
  formula: null,
  compare: [{ series: 0, label: "signup", breakdown: null, total: 150, data: [] }],
  meta: { query_ms: 5, rows_read: 10, cached: false, computed_at: at },
};

const layout = (mode = "link") => ({
  share: { mode, expires_at: "2026-12-22T10:00:00Z", max_range_days: 30, timezone: "Europe/Rome" },
  target: {
    type: "dashboard",
    id: "dsh_1",
    name: "Growth",
    description: "The weekly numbers",
    interval: null,
    tiles: [
      {
        id: "num",
        type: "stat",
        title: "Signups",
        w: 3,
        h: 1,
        insight: { name: "Signups", kind: "trends" },
        available: true,
      },
      {
        id: "orders",
        type: "insight",
        title: null,
        w: 6,
        h: 3,
        insight: { name: "Orders by plan", kind: "sql" },
        available: false,
      },
      {
        id: "notes",
        type: "text",
        title: "Notes",
        w: 3,
        h: 2,
        text: "Read **this** first",
        insight: null,
        available: true,
      },
    ],
  },
  range: "7d",
  ranges: ["1h", "24h", "7d", "30d"],
  result: null,
});

describe("the public page", () => {
  it("draws the shared dashboard with the token as the only credential", async () => {
    const api = mockApi({
      ops: {
        "shares.view": (input) => (input.tile_id ? { ...layout(), result: trends } : layout()),
      },
    });
    const r = renderRoute(`/s/${TOKEN}?exp=1900000000&sig=abc&filters=e30`, { api });
    expect(await r.findByRole("heading", { level: 1, name: "Growth" })).toBeTruthy();
    // the stat runs through shares.view with its tile id and the signed params, never insights.query
    expect(await r.findByText("300")).toBeTruthy();
    expect(await r.findByText("Not available in shared views")).toBeTruthy();
    expect((await r.findByText("this")).tagName).toBe("STRONG");
    const run = api.calls.find(
      (c) => c.name === "shares.view" && (c.input as { tile_id?: string }).tile_id,
    );
    expect(run?.input).toEqual({
      token: TOKEN,
      exp: 1900000000,
      filters: "e30",
      sig: "abc",
      range: "7d",
      tile_id: "num",
    });
    expect(api.calls.some((c) => c.name === "insights.query" || c.kind === "request")).toBe(false);
    expect(r.getByText(/Times in Europe\/Rome/)).toBeTruthy();
  });

  it("offers only the ranges the share allows and puts the pick in the URL", async () => {
    const api = mockApi({ ops: { "shares.view": () => layout() } });
    const r = renderRoute(`/s/${TOKEN}`, { api });
    await r.user.click(await r.findByRole("button", { name: "Time range" }));
    const items = await r.findAllByRole("menuitem");
    expect(items.map((i) => i.textContent)).toEqual([
      "Last hour",
      "Last 24 hours",
      "Last 7 days",
      "Last 30 days",
    ]);
    await r.user.click(items[3]);
    await waitFor(() => expect(r.router.state.location.search).toMatchObject({ range: "30d" }));
    await waitFor(() =>
      expect(api.calls.some((c) => (c.input as { range?: string }).range === "30d")).toBe(true),
    );
  });

  it("a dashboard link offers its downloads on each runnable chart tile", async () => {
    const base = layout();
    const chart = {
      id: "chart",
      type: "insight",
      title: "Signups by day",
      w: 6,
      h: 3,
      insight: { name: "Signups", kind: "trends" },
      available: true,
    };
    const api = mockApi({
      ops: {
        "shares.view": (input) => ({
          ...base,
          share: { ...base.share, export_formats: ["xlsx"] },
          target: { ...base.target, tiles: [...base.target.tiles, chart] },
          result: input.tile_id ? trends : null,
        }),
        "shares.export": () => {
          throw new ApiError(429, "rate_limited", "too many exports of this link");
        },
      },
    });
    const r = renderRoute(`/s/${TOKEN}`, { api });
    const menu = await r.findByRole("button", { name: "Export Signups by day" });
    // text, stat and unavailable tiles get no menu; the dashboard page itself has none
    expect(r.getAllByRole("button", { name: /^Export/ })).toHaveLength(1);
    await r.user.click(menu);
    await r.user.click(await r.findByRole("menuitem", { name: "Download XLSX" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "shares.export")?.input).toMatchObject({
        tile_id: "chart",
        format: "xlsx",
      }),
    );
    expect(await r.findByText("too many exports of this link")).toBeTruthy();
  });

  it("an insight share exports from the page header in the allowed formats only", async () => {
    const saved: Blob[] = [];
    const had = URL.createObjectURL;
    URL.createObjectURL = (b: Blob | MediaSource) => {
      saved.push(b as Blob);
      return "blob:x";
    };
    try {
      const insight = {
        ...layout(),
        share: { ...layout().share, export_formats: ["csv", "png"] },
        target: {
          type: "insight",
          id: "ins_1",
          name: "Signups",
          interval: null,
          tiles: [
            {
              id: "insight",
              type: "insight",
              title: null,
              w: 12,
              h: 4,
              insight: { name: "Signups", kind: "trends" },
              available: true,
            },
          ],
        },
      };
      const api = mockApi({
        ops: {
          "shares.view": (input) => ({ ...insight, result: input.tile_id ? trends : null }),
          "shares.export": () => ({
            status: "done",
            export_id: "exr_1",
            name: "Signups.csv",
            content_type: "text/csv",
            content_base64: btoa("Date,signup\r\n"),
            url: "https://ket.example.com/api/v1/objects/x",
          }),
        },
      });
      const r = renderRoute(`/s/${TOKEN}?sig=abc&exp=1900000000`, { api });
      await r.user.click(await r.findByRole("button", { name: "Export" }));
      const items = await r.findAllByRole("menuitem");
      expect(items.map((i) => i.textContent)).toEqual(["Download CSV", "Download PNG"]);
      await r.user.click(items[0]);
      await waitFor(() => expect(saved).toHaveLength(1));
      expect(await saved[0].text()).toBe("Date,signup\r\n");
      expect(api.calls.find((c) => c.name === "shares.export")?.input).toMatchObject({
        token: TOKEN,
        sig: "abc",
        exp: 1900000000,
        range: "7d",
        tile_id: "insight",
        format: "csv",
        inline: true,
      });
    } finally {
      URL.createObjectURL = had;
    }
  });

  it("a link without downloads shows no Export menu", async () => {
    const api = mockApi({ ops: { "shares.view": () => layout() } });
    const r = renderRoute(`/s/${TOKEN}`, { api });
    await r.findByRole("heading", { level: 1, name: "Growth" });
    expect(r.queryByRole("button", { name: /^Export/ })).toBeNull();
  });

  it("says a dead link is not available, without telling why", async () => {
    const api = mockApi({
      ops: {
        "shares.view": () => {
          throw new ApiError(404, "not_found", "share not found");
        },
      },
    });
    const r = renderRoute(`/s/${TOKEN}`, { api });
    expect(await r.findByText("This link is not available")).toBeTruthy();
  });
});

const member = me({
  orgs: [
    {
      ...org(
        "acme",
        [
          project(
            "app",
            [env("production", "production")],
            ["insights:read", "insights:write", "dashboards:share", "members:read"],
          ),
        ],
        "owner",
      ),
      permissions: ["dashboards:share", "members:read"],
    },
  ],
});

const share = (over: Record<string, unknown> = {}) => ({
  id: "shl_1",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: "env_production",
  target_type: "dashboard",
  target_id: "dsh_1",
  target_name: "Growth",
  mode: "link",
  label: "Board meeting",
  token_hint: "x9Qa",
  signed: false,
  allowed_origins: [],
  locked_filters: [],
  max_range_days: 90,
  status: "active",
  expires_at: "2099-12-22T10:00:00Z",
  revoked_at: null,
  last_viewed_at: null,
  created_by: "mem_1",
  created_at: at,
  ...over,
});

const dashboard = {
  id: "dsh_1",
  project_id: "prj_app",
  name: "Growth",
  description: null,
  tiles: [],
  variables: { range: "7d" },
  created_by: "mem_1",
  created_at: at,
  updated_at: at,
};

type Handler = (input: Record<string, unknown>) => unknown;
const apiWith = (ops: Partial<Record<OpName, Handler>>) =>
  mockApi({
    requests: signedIn(member),
    ops: { "insights.list": () => ({ insights: [] }), ...ops },
  });

describe("the Share dialog", () => {
  it("creates a signed embed and shows the link, iframe and embed key once", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard,
      "shares.list": () => ({ shares: [share()], next: null }),
      "shares.create": () => ({
        share: share({ mode: "embed", signed: true, id: "shl_2" }),
        token: TOKEN,
        url: `https://ket.example.com/s/${TOKEN}`,
        embed_secret: "secret-key-1",
      }),
    });
    const r = renderRoute("/acme/app/production/dashboards/dsh_1", { api });
    await r.user.click(await r.findByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    // the target's existing link is listed with its label
    expect(await within(dlg).findByText("Board meeting")).toBeTruthy();
    await r.user.click(within(dlg).getByRole("button", { name: "Embed" }));
    const origins = within(dlg).getByRole("textbox", { name: "Allowed origins" });
    await r.user.type(origins, "https://admin.example.com/");
    await r.user.click(within(dlg).getByRole("switch", { name: "Require signed URLs" }));
    await r.user.click(within(dlg).getByRole("button", { name: "Create embed" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "shares.create")?.input).toEqual({
        env_id: "env_production",
        target_type: "dashboard",
        target_id: "dsh_1",
        mode: "embed",
        expires_in_days: 30,
        max_range_days: 90,
        allowed_origins: ["https://admin.example.com"],
        signed: true,
      }),
    );
    const done = await r.findByRole("dialog");
    expect(
      await within(done).findByDisplayValue(`https://ket.example.com/s/${TOKEN}`),
    ).toBeTruthy();
    expect(within(done).getByText("secret-key-1")).toBeTruthy();
    expect(within(done).getByText(/<iframe src="https:\/\/ket.example.com\/s\//)).toBeTruthy();
    // the secrets are shown once: Esc does not close them, only Done does
    await r.user.keyboard("{Escape}");
    expect(within(done).getByText("secret-key-1")).toBeTruthy();
    await r.user.click(within(done).getByRole("button", { name: "Done" }));
    await waitFor(() => expect(r.queryByRole("dialog")).toBeNull());
  });

  it("allows downloads in the picked formats", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard,
      "shares.list": () => ({ shares: [share({ allow_export: true })], next: null }),
      "shares.create": () => ({
        share: share({ id: "shl_2", allow_export: true, export_formats: ["csv", "xlsx"] }),
        token: TOKEN,
        url: `https://ket.example.com/s/${TOKEN}`,
        embed_secret: null,
      }),
    });
    const r = renderRoute("/acme/app/production/dashboards/dsh_1", { api });
    await r.user.click(await r.findByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    expect(await within(dlg).findByText(/downloads on/)).toBeTruthy();
    await r.user.click(within(dlg).getByRole("switch", { name: "Allow downloads" }));
    await r.user.click(within(dlg).getByRole("checkbox", { name: "PNG" }));
    await r.user.click(within(dlg).getByRole("checkbox", { name: "Excel" }));
    await r.user.click(within(dlg).getByRole("button", { name: "Create link" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "shares.create")?.input).toMatchObject({
        mode: "link",
        allow_export: true,
        export_formats: ["csv", "xlsx"],
      }),
    );
  });

  it("needs at least one origin for an embed", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard,
      "shares.list": () => ({ shares: [], next: null }),
    });
    const r = renderRoute("/acme/app/production/dashboards/dsh_1", { api });
    await r.user.click(await r.findByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("button", { name: "Embed" }));
    await r.user.click(within(dlg).getByRole("button", { name: "Create embed" }));
    expect((await within(dlg).findByRole("alert")).textContent).toMatch(/at least one origin/);
    expect(api.calls.some((c) => c.name === "shares.create")).toBe(false);
  });

  it("accepts * and says any site can embed it", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard,
      "shares.list": () => ({ shares: [], next: null }),
    });
    const r = renderRoute("/acme/app/production/dashboards/dsh_1", { api });
    await r.user.click(await r.findByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("button", { name: "Embed" }));
    await r.user.type(within(dlg).getByRole("textbox", { name: "Allowed origins" }), "*");
    expect(within(dlg).getByText("Any site can embed this.")).toBeTruthy();
    await r.user.click(within(dlg).getByRole("button", { name: "Create embed" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "shares.create")?.input).toMatchObject({
        allowed_origins: ["*"],
      }),
    );
  });

  it("refuses an invalid origin before calling the server", async () => {
    const api = apiWith({
      "dashboards.get": () => dashboard,
      "shares.list": () => ({ shares: [], next: null }),
    });
    const r = renderRoute("/acme/app/production/dashboards/dsh_1", { api });
    await r.user.click(await r.findByRole("button", { name: "Share" }));
    const dlg = await r.findByRole("dialog");
    await r.user.click(within(dlg).getByRole("button", { name: "Embed" }));
    await r.user.type(
      within(dlg).getByRole("textbox", { name: "Allowed origins" }),
      "https://*.example.com/path",
    );
    await r.user.click(within(dlg).getByRole("button", { name: "Create embed" }));
    expect(await within(dlg).findByRole("alert")).toBeTruthy();
    expect(api.calls.some((c) => c.name === "shares.create")).toBe(false);
  });
});

describe("/:org/settings/shares", () => {
  it("lists the org's links and revokes one after confirming", async () => {
    const api = apiWith({
      "shares.list": () => ({
        shares: [
          share(),
          share({ id: "shl_2", mode: "embed", signed: true, label: null, last_viewed_at: at }),
        ],
        next: null,
      }),
      "members.list": () => ({
        members: [{ id: "mem_1", name: "Ada Lovelace", email: "ada@example.com" }],
      }),
      "shares.revoke": () => share({ status: "revoked" }),
    });
    const r = renderRoute("/acme/settings/shares", { api });
    const table = await r.findByRole("table", { name: "Public links" });
    expect(await within(table).findByText("Board meeting")).toBeTruthy();
    expect(within(table).getByText(/Embed ··x9Qa · signed/)).toBeTruthy();
    expect((await within(table).findAllByText("Ada Lovelace")).length).toBe(2);
    expect(within(table).getAllByRole("link", { name: "Growth" })[0].getAttribute("href")).toBe(
      "/acme/app/production/dashboards/dsh_1",
    );
    await r.user.click(within(table).getAllByRole("button", { name: "Actions for Growth" })[0]);
    await r.user.click(await r.findByRole("menuitem", { name: "Revoke…" }));
    const confirm = await r.findByRole("alertdialog");
    await r.user.click(within(confirm).getByRole("button", { name: "Revoke" }));
    await waitFor(() =>
      expect(api.calls.find((c) => c.name === "shares.revoke")?.input).toEqual({
        env_id: "env_production",
        id: "shl_1",
      }),
    );
  });
});

describe("/:org/settings/shares, deleted targets", () => {
  it("shows a live share of a deleted dashboard as Target deleted", async () => {
    const api = apiWith({
      "shares.list": () => ({ shares: [share({ target_name: null })], next: null }),
      "members.list": () => ({ members: [] }),
    });
    const r = renderRoute("/acme/settings/shares", { api });
    const table = await r.findByRole("table", { name: "Public links" });
    expect(await within(table).findByText("Target deleted")).toBeTruthy();
    expect(within(table).queryByText("Active")).toBeNull();
  });
});

describe("snippets and the tile limiter", () => {
  it("escapes the iframe title", () => {
    expect(iframeSnippet("https://k/s/t", `A & <b> "x"`)).toContain(
      'title="A &amp; &lt;b&gt; &quot;x&quot;"',
    );
  });

  it("runs at most max calls at once, in order", async () => {
    const run = limiter(2);
    let now = 0;
    let peak = 0;
    const order: number[] = [];
    const gates: (() => void)[] = [];
    const calls = [0, 1, 2, 3, 4].map((i) =>
      run(async () => {
        now++;
        peak = Math.max(peak, now);
        order.push(i);
        await new Promise<void>((go) => gates.push(go));
        now--;
      }),
    );
    while (order.length < 5) {
      await new Promise((go) => setTimeout(go, 0));
      gates.shift()?.();
      // a call started while one finishes must still wait its turn
      void run(async () => {
        now++;
        peak = Math.max(peak, now);
        now--;
      });
    }
    for (const go of gates) go();
    await Promise.all(calls);
    expect(peak).toBe(2);
    expect(order).toEqual([0, 1, 2, 3, 4]);
  });
});

describe("origin helpers", () => {
  it("parses and checks exact origins", () => {
    expect(parseOrigins("https://a.example.com/, https://b.example.com:8443\nhttp://x")).toEqual([
      "https://a.example.com",
      "https://b.example.com:8443",
      "http://x",
    ]);
    expect(isOrigin("https://a.example.com")).toBe(true);
    expect(isOrigin("https://a.example.com/path")).toBe(false);
    expect(isOrigin("https://*.example.com")).toBe(true);
    expect(isOrigin("*")).toBe(true);
    expect(isOrigin("http://localhost:5180")).toBe(true);
    expect(isOrigin("*.example.com")).toBe(false);
    expect(isOrigin("https://a.com;")).toBe(false);
    expect(isOrigin("ftp://a.example.com")).toBe(false);
  });
});
