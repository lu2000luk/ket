// Marketing pages (08 "Marketing", #216) against the mocked API, with the screenshot fixtures: a script provider's
// generated connection form, a repo template opening read-only with its files and repo link, the CRM sync preview and
// the deliveries filters reaching deliveries.list.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput, OpName } from "@/lib/api";
import type { Me } from "@/lib/session";
import { mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { ME } from "../../e2e/shots.manifest";
import { MARKETING_SHOTS } from "../../e2e/shots.marketing";

type Handler = (input: OpInput) => unknown;

function api(shot: string, extra: Partial<Record<OpName, Handler>> = {}) {
  const fixtures = MARKETING_SHOTS.find((s) => s.name === shot)?.ops ?? {};
  const ops = Object.fromEntries(
    Object.entries(fixtures).map(([name, f]) => [
      name,
      (i: OpInput) => (typeof f === "function" ? f(i) : structuredClone(f)),
    ]),
  ) as Partial<Record<OpName, Handler>>;
  return mockApi({ requests: signedIn(ME as Me), ops: { ...ops, ...extra } });
}
const calls = (a: ReturnType<typeof api>, name: string) =>
  a.calls
    .filter((c) => c.kind === "op" && c.name === name)
    .map((c) => c.input as Record<string, unknown>);

describe("channels", () => {
  it("a script provider gets a form from its config schema and a project-secret picker", async () => {
    const a = api("channels", { "channels.connect": (i) => ({ id: "chn_new", ...i }) });
    const { findAllByRole, findByRole, user } = renderRoute(
      "/acme/app/production/messaging/channels",
      {
        api: a,
      },
    );
    await user.click((await findAllByRole("button", { name: "Connect channel" }))[0]);
    const dialog = within(await findByRole("dialog"));
    await user.click(dialog.getByRole("combobox", { name: "Provider" }));
    await user.click(await findByRole("option", { name: /Brevo/ }));
    // the schema's fields: from (required), the ket-secret picker and the boolean switch
    expect(await dialog.findByText("API key secret")).toBeTruthy();
    expect(dialog.getByRole("switch", { name: /Sandbox/ })).toBeTruthy();
    await user.type(dialog.getByRole("textbox", { name: /From address/ }), "team@acme.dev");
    await user.click(dialog.getByRole("button", { name: "Connect" }));
    // the secret picker is required: nothing sent until it is chosen
    expect(calls(a, "channels.connect")).toHaveLength(0);
  });
});

describe("templates", () => {
  it("a repo template is read-only, shows its files and links to the repo browser", async () => {
    const { findByRole, findByText, queryByRole } = renderRoute(
      "/acme/app/production/messaging/templates/receipt",
      { api: api("template-repo") },
    );
    expect(await findByText("messages/receipt.mjml")).toBeTruthy();
    const link = await findByRole("link", { name: /Edit in the repo browser/ });
    expect(link.getAttribute("href")).toContain("path=messages%2Freceipt.mjml");
    expect(queryByRole("button", { name: "Save" })).toBeNull();
    expect(await findByText("Commit per environment")).toBeTruthy();
  });

  it("previews the draft for the chosen locale", async () => {
    const a = api("template-editor");
    const { findByText } = renderRoute("/acme/app/production/messaging/templates/welcome", {
      api: a,
    });
    expect(await findByText("Welcome to Acme, Ada")).toBeTruthy();
    await waitFor(() => expect(calls(a, "templates.render_preview").length).toBeGreaterThan(0));
    expect(calls(a, "templates.render_preview")[0]).toMatchObject({
      key: "welcome",
      locale: "en",
      content: { default_locale: "en" },
    });
  });
});

describe("links", () => {
  it("saves the link domains of a self-hosted redirector, an emptied one as null", async () => {
    const a = api("links", { "links.settings_update": (i) => i });
    const { findByRole, user } = renderRoute("/acme/app/production/messaging/links", { api: a });
    await user.click(await findByRole("button", { name: "Link settings" }));
    const dialog = within(await findByRole("dialog"));
    const links = await dialog.findByRole("textbox", { name: "Short link base URL" });
    expect((links as HTMLInputElement).value).toBe("https://go.acme.dev/l");
    await user.clear(links);
    await user.type(links, "https://go.acme.dev/x");
    await user.type(dialog.getByRole("textbox", { name: "Referral link base URL" }), "  ");
    await user.click(dialog.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(a, "links.settings_update")).toHaveLength(1));
    expect(calls(a, "links.settings_update")[0]).toMatchObject({
      links_base_url: "https://go.acme.dev/x",
      referrals_base_url: null,
    });
  });

  it("edits the click filters: preset chips, custom lines, a live test against the draft", async () => {
    const a = api("links", { "links.settings_update": (i) => i });
    const { findByRole, user } = renderRoute("/acme/app/production/messaging/links", { api: a });
    await user.click(await findByRole("button", { name: "Link settings" }));
    const dialog = within(await findByRole("dialog"));
    await user.click(dialog.getByRole("tab", { name: "Click filters" }));
    // the block side's chips come first; saved presets start pressed
    const [ai] = await dialog.findAllByRole("button", { name: "AI crawlers" });
    expect(ai.getAttribute("aria-pressed")).toBe("true");
    const [search] = dialog.getAllByRole("button", { name: "Search engines" });
    await user.click(search);
    expect(search.getAttribute("aria-pressed")).toBe("true");
    const [monitoring] = dialog.getAllByRole("button", { name: "Uptime and monitoring" });
    await user.click(monitoring);
    const [uas] = dialog.getAllByRole("textbox", { name: "User agents" });
    await user.type(uas, "{enter}  HeadlessChrome  ");
    await user.type(
      dialog.getByRole("textbox", { name: "User agent" }),
      "Mozilla/5.0 (compatible; GPTBot/1.2)",
    );
    expect(await dialog.findByText("Not counted")).toBeTruthy();
    expect(dialog.getByText("AI crawlers · GPTBot")).toBeTruthy();
    expect(calls(a, "links.filter_test").at(-1)?.filters).toMatchObject({
      presets_block: ["ai_crawlers", "non_browser", "search_engines"],
    });
    await user.click(dialog.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(a, "links.settings_update")).toHaveLength(1));
    expect(calls(a, "links.settings_update")[0].filters).toEqual({
      ua_block: [
        "/^python-/",
        "AcmeLoadTester/2.4 (internal; +https://wiki.acme.dev/load-testing)",
        "HeadlessChrome",
      ],
      ip_block: ["10.0.0.0/8", "2001:db8:acme::/48"],
      ua_allow: [],
      ip_allow: ["203.0.113.7"],
      presets_block: ["ai_crawlers", "non_browser", "search_engines"],
      presets_allow: [],
    });
  });

  it("shows the filtered visits next to a link's clicks and saves its click filter switch", async () => {
    const a = api("links", { "links.update": (i) => i });
    const { findByRole, findByText, user } = renderRoute("/acme/app/production/messaging/links", {
      api: a,
    });
    await user.click(await findByText("Spring campaign hero"));
    const dialog = within(await findByRole("dialog"));
    expect(await dialog.findByText("Filtered")).toBeTruthy();
    expect(await dialog.findByText("97")).toBeTruthy();
    const sw = dialog.getByRole("switch", { name: "Apply click filters" });
    expect(sw.getAttribute("aria-checked")).toBe("true");
    await user.click(sw);
    await user.click(dialog.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(a, "links.update")).toHaveLength(1));
    expect(calls(a, "links.update")[0]).toMatchObject({ click_filters: false });
  });
});

describe("CRM sync", () => {
  it("shows what the next run would change and the last run's errors", async () => {
    const { findByText } = renderRoute("/acme/app/production/messaging/crm/asy_lapsed", {
      api: api("crm-sync"),
    });
    expect(await findByText("Next run")).toBeTruthy();
    expect(await findByText("ada@example.com")).toBeTruthy();
    expect(await findByText("INVALID_SESSION_ID: Session expired or invalid")).toBeTruthy();
  });
});

describe("deliveries", () => {
  it("passes the URL filters to deliveries.list", async () => {
    const a = api("deliveries");
    const { findAllByText } = renderRoute(
      "/acme/app/production/messaging/deliveries?template_id=tpl_welcome&journey_id=jrn_weekly&status=bounced",
      { api: a },
    );
    await findAllByText("Bounced");
    expect(calls(a, "deliveries.list").at(-1)).toMatchObject({
      template_id: "tpl_welcome",
      journey_id: "jrn_weekly",
      status: "bounced",
    });
  });
});

describe("ad spend", () => {
  it("passes the URL's group_by, split, compare and test-account choice to ad_spend.report", async () => {
    const a = api("ad-spend");
    const { findAllByText } = renderRoute(
      "/acme/app/production/attribution/spend?by=platform&split=campaign&compare=previous&tests=include&range=7d",
      { api: a },
    );
    await findAllByText("brand-search-eu");
    expect(calls(a, "ad_spend.report").at(-1)).toMatchObject({
      group_by: "platform",
      split_by: "campaign",
      compare: "previous",
      filter_test_accounts: false,
      date_range: { from: "-7d" },
    });
  });

  it("creates a map from a suggestion", async () => {
    const a = api("ad-spend-mapping", {
      "ad_campaign_maps.create": (i) => ({ id: "acm_new", ...i }),
    });
    const { findAllByRole, user } = renderRoute("/acme/app/production/attribution/spend/mapping", {
      api: a,
    });
    await user.click((await findAllByRole("button", { name: "Create map" }))[0]);
    await waitFor(() => expect(calls(a, "ad_campaign_maps.create")).toHaveLength(1));
    expect(calls(a, "ad_campaign_maps.create")[0]).toMatchObject({ platform: "meta_ads" });
  });

  it("edits default goals in the goal list: one revenue goal at a time, saved as goals", async () => {
    const a = api("ad-spend-settings", { "ad_spend_settings.update": (i) => i });
    const { findByRole, getAllByRole, user } = renderRoute(
      "/acme/app/production/attribution/spend/settings",
      { api: a },
    );
    const list = await findByRole("list", { name: "Default goals" });
    const revenue = within(list).getAllByRole("switch", { name: "Revenue" });
    await user.click(revenue[1]);
    expect(revenue[0].getAttribute("aria-checked")).toBe("false");
    expect(revenue[1].getAttribute("aria-checked")).toBe("true");
    const save = getAllByRole("button", { name: "Save" });
    await user.click(save.find((b) => list.closest("form")?.contains(b)) as HTMLElement);
    await waitFor(() => expect(calls(a, "ad_spend_settings.update")).toHaveLength(1));
    expect(calls(a, "ad_spend_settings.update")[0].goals).toMatchObject([
      { event: "purchase_completed", revenue: false },
      { event: "signup_completed", revenue: true, customer: true },
    ]);
  });
});

describe("attribution explorer", () => {
  it("compares every model with the default options", async () => {
    const a = api("explorer");
    const { findAllByText } = renderRoute(
      "/acme/app/production/attribution/explorer?goal=subscription_started&lookback=90",
      { api: a },
    );
    await findAllByText("Paid Social");
    expect(calls(a, "attribution.compare").at(-1)).toMatchObject({
      goal: { event: "subscription_started" },
      group_by: "channel",
      lookback_days: 90,
      exclude_direct: true,
      include_unattributed: false,
      repeat_conversions: false,
    });
    expect(calls(a, "attribution.paths")).toHaveLength(0);
  });

  it("sends an env default goal as a saved goal", async () => {
    const a = api("explorer");
    const { findAllByText } = renderRoute(
      "/acme/app/production/attribution/explorer?goal=goal:purchase",
      { api: a },
    );
    await findAllByText("Paid Social");
    expect(calls(a, "attribution.compare").at(-1)).toMatchObject({
      goal: { kind: "saved", key: "purchase" },
    });
  });

  it("filters paths by length", async () => {
    const a = api("explorer-paths");
    const { findAllByText, findByRole, user } = renderRoute(
      "/acme/app/production/attribution/explorer?goal=subscription_started&view=paths&repeat=1",
      { api: a },
    );
    await findAllByText("Organic Search");
    expect(calls(a, "attribution.paths").at(-1)).not.toHaveProperty("lengths");
    expect(calls(a, "attribution.paths").at(-1)).toMatchObject({ repeat_conversions: true });
    const lengths = await findByRole("group", { name: "Path length" });
    await user.click(within(lengths).getByRole("button", { name: "5+" }));
    await waitFor(() =>
      expect(calls(a, "attribution.paths").at(-1)).toMatchObject({ lengths: [5] }),
    );
  });
});

describe("ad spend readiness and audit", () => {
  it("shows the readiness checklist with its failing items and their fixes", async () => {
    const a = api("ad-spend");
    const { findByText, findAllByText } = renderRoute("/acme/app/production/attribution/spend", {
      api: a,
    });
    await findAllByText("3 of 6 ready");
    await findByText("A customer goal");
    await findByText("Count Sign-up as new customers");
    expect(calls(a, "ad_spend.diagnose")[0]).toMatchObject({ env_id: "env_production" });
  });

  it("applies a fix through its Op and Undo calls the inverse with the created id", async () => {
    const a = api("ad-spend-audit", {
      "ad_campaign_maps.create": (i) => ({ id: "acm_new", ...i }),
      "ad_campaign_maps.delete": () => ({ ok: true }),
    });
    const { findAllByRole, findByRole, user } = renderRoute(
      "/acme/app/production/attribution/spend/audit?issue=not_linked",
      { api: a },
    );
    await user.click((await findAllByRole("button", { name: "Apply" }))[0]);
    await waitFor(() => expect(calls(a, "ad_campaign_maps.create")).toHaveLength(1));
    expect(calls(a, "ad_campaign_maps.create")[0]).toMatchObject({ campaign_id: "cmp_2" });
    await user.click(await findByRole("button", { name: "Undo" }));
    await waitFor(() =>
      expect(calls(a, "ad_campaign_maps.delete")[0]).toMatchObject({ id: "acm_new" }),
    );
  });

  it("lists the issue types with counts and filters by one", async () => {
    const a = api("ad-spend-audit");
    const { findAllByText, findByRole, findByText, user } = renderRoute(
      "/acme/app/production/attribution/spend/audit",
      { api: a },
    );
    await findAllByText("Spring Prospecting");
    const chip = await findByRole("button", { name: /Unknown utm_source/ });
    await user.click(chip);
    await findByText("b2b_q3, webinar_eu");
    expect(chip.getAttribute("aria-pressed")).toBe("true");
  });

  it("applies the safe batch in sequence", async () => {
    const a = api("ad-spend-audit", {
      "ad_campaign_maps.create": (i) => ({ id: "acm_new", ...i }),
      "ad_spend_settings.update": (i) => i,
    });
    const { findByRole, user } = renderRoute("/acme/app/production/attribution/spend/audit", {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Review 2 safe changes" }));
    await user.click(await findByRole("button", { name: "Apply 2 changes" }));
    await waitFor(() => expect(calls(a, "ad_spend_settings.update")).toHaveLength(1));
    expect(calls(a, "ad_campaign_maps.create")).toHaveLength(1);
  });
});
