import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { env, forbidden, me, mockApi, org, project, signedIn, unauthenticated } from "@/test/api";
import { renderRoute } from "@/test/render";

const volume = () => ({
  rows: [
    { event: "$pageview", count: 1200, users: 300, bucket: null },
    { event: "signup", count: 34, users: 30, bucket: null },
  ],
});

const flags = () => ({
  flags: [
    { key: "new-ui", name: "New UI", enabled: true },
    { key: "beta", name: null, enabled: false },
  ],
  next: null,
});

function signedInApi(m = me(), ops = {}) {
  return mockApi({ requests: signedIn(m), ops: { "events.volume": volume, ...ops } });
}

describe("routing and auth (08 §2.5, §2.8)", () => {
  it("/ opens the first visible environment", async () => {
    const { router, findByRole } = renderRoute("/", { api: signedInApi() });
    expect(await findByRole("heading", { name: "Production overview" })).toBeTruthy();
    expect(router.state.location.pathname).toBe("/acme/app/production");
  });

  it("a signed-out member goes to /login with the way back", async () => {
    const api = mockApi({
      requests: { "GET /me": unauthenticated, "GET /instance": signedIn()["GET /instance"] },
    });
    const { router, findByRole } = renderRoute("/acme/app/staging/flags", { api });
    expect(await findByRole("heading", { name: "Sign in" })).toBeTruthy();
    expect(router.state.location.pathname).toBe("/login");
    expect(router.state.location.search).toEqual({ next: "/acme/app/staging/flags" });
  });

  it("reserved, unknown and foreign slugs are not found", async () => {
    for (const path of ["/admin", "/other", "/acme/nope", "/acme/app/nope"]) {
      const { findByText, unmount } = renderRoute(path, { api: signedInApi() });
      expect(await findByText("Page not found")).toBeTruthy();
      unmount();
    }
  });

  it("a member without orgs sees an empty state", async () => {
    const { findByText } = renderRoute("/", { api: signedInApi(me({ orgs: [] })) });
    expect(await findByText("No organization yet")).toBeTruthy();
  });

  it("an org page lists the member's projects", async () => {
    const { findByRole } = renderRoute("/acme", { api: signedInApi() });
    const list = await findByRole("list", { name: "Projects" });
    expect(within(list).getByRole("link", { name: "APP" }).getAttribute("href")).toBe(
      "/acme/app/production",
    );
  });
});

describe("env chrome", () => {
  it("shows the env kind and colors production", async () => {
    const { findByRole, container } = renderRoute("/acme/app/production", { api: signedInApi() });
    await findByRole("heading", { name: "Production overview" });
    expect(container.querySelector("[data-env-kind=production]")).toBeTruthy();
    expect(await findByRole("button", { name: "Environment: Production" })).toBeTruthy();
  });

  it("nav lists only areas the member may read", async () => {
    const m = me({
      orgs: [
        org("acme", [
          project("app", [env("production", "production")], ["flags:read", "events:read"]),
        ]),
      ],
    });
    const { findByRole } = renderRoute("/acme/app/production", { api: signedInApi(m) });
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).getByRole("link", { name: "Flags" })).toBeTruthy();
    expect(within(nav).queryByRole("link", { name: "Scripts" })).toBeNull();
    expect(within(nav).queryByRole("link", { name: "Secrets" })).toBeNull();
  });

  it("switching env keeps a project-level sub-path", async () => {
    const { findByRole, router, user } = renderRoute("/acme/app/production/flags/new-ui", {
      api: signedInApi(),
    });
    await user.click(await findByRole("button", { name: "Environment: Production" }));
    await user.click(await findByRole("menuitemradio", { name: /Staging/ }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/staging/flags/new-ui"),
    );
  });

  it("pages that are not built are not found and stay out of the nav (no placeholders)", async () => {
    const { findByText, findByRole } = renderRoute("/acme/app/production/behavior", {
      api: signedInApi(),
    });
    expect(await findByText("Page not found")).toBeTruthy();
    const nav = await findByRole("navigation", { name: "Main" });
    expect(within(nav).queryByRole("link", { name: "Behavior spaces" })).toBeNull();
  });
});

describe("overview data loading (08 §2.6)", () => {
  it("shows event volume from events.volume", async () => {
    const api = signedInApi();
    const { findByRole } = renderRoute("/acme/app/production", { api });
    const table = await findByRole("table", { name: "Top events" });
    expect(await within(table).findByText("$pageview")).toBeTruthy();
    expect(within(table).getByText("1,200")).toBeTruthy();
    expect(api.calls).toContainEqual({
      kind: "op",
      name: "events.volume",
      input: { env_id: "env_production", interval: "total", limit: 10_000 },
    });
    expect(api.csrf).toBe("csrf-1");
  });

  it("totals every event name but lists only the top 10", async () => {
    const many = () => ({
      rows: Array.from({ length: 12 }, (_, i) => ({
        event: `e${i}`,
        count: 100,
        users: 1,
        bucket: null,
      })),
    });
    const { findByRole, findByText } = renderRoute("/acme/app/production", {
      api: signedInApi(me(), { "events.volume": many }),
    });
    const table = await findByRole("table", { name: "Top events" });
    await waitFor(() => expect(within(table).getAllByRole("row")).toHaveLength(11));
    expect(await findByText("1,200")).toBeTruthy();
  });

  it("a 403 renders an inline no-access state", async () => {
    const { findByText } = renderRoute("/acme/app/production", {
      api: signedInApi(me(), { "events.volume": forbidden }),
    });
    expect(await findByText("No access")).toBeTruthy();
  });
});

describe("command palette", () => {
  it("opens with Ctrl+K, navigates, and finds flags", async () => {
    const api = signedInApi(me(), { "flags.list": flags });
    const { findByRole, user, router } = renderRoute("/acme/app/staging", { api });
    await findByRole("heading", { name: "Staging overview" });
    await user.keyboard("{Control>}k{/Control}");
    const input = await findByRole("combobox", { name: /Search pages/ });
    await user.type(input, "New UI");
    await user.click(await findByRole("option", { name: "Flag: New UI" }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/staging/flags/new-ui"),
    );
  });

  it("opens the request of a pasted ray id, and its Worker's logs by the ray", async () => {
    const app = project("app", [env("staging", "staging")], ["insights:read", "analytics:read"]);
    const api = signedInApi(me({ orgs: [org("acme", [app])] }), {
      "otel_logs.search": () => ({ logs: [], next: null }),
    });
    const { findByRole, queryByRole, user, router } = renderRoute("/acme/app/staging", { api });
    await findByRole("heading", { name: "Staging overview" });
    await user.keyboard("{Control>}k{/Control}");
    let input = await findByRole("combobox", { name: /Search pages/ });
    // sixteen digits, not fifteen
    await user.click(input);
    await user.paste("230b030023ae282");
    expect(queryByRole("option", { name: /Open request/ })).toBeNull();
    await user.paste("2-SJC");
    await user.click(await findByRole("option", { name: "Open request 230b030023ae2822-SJC" }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe(
        "/acme/app/staging/requests/230b030023ae2822-SJC",
      ),
    );

    await user.keyboard("{Control>}k{/Control}");
    input = await findByRole("combobox", { name: /Search pages/ });
    // it opens with the last search
    await user.clear(input);
    await user.paste("230b030023ae2822-SJC");
    await user.click(await findByRole("option", { name: /Worker logs of ray/ }));
    await waitFor(() => {
      const read = api.calls.filter((c) => c.name === "otel_logs.search").at(-1)?.input as {
        q?: string;
        attributes?: unknown;
      };
      expect(read?.attributes).toEqual([{ key: "cloudflare.ray_id", value: "230b030023ae2822" }]);
      expect(read?.q).toBeUndefined();
    });
  });

  it("toggles a flag outside production right away", async () => {
    let toggled: unknown;
    const api = signedInApi(me(), {
      "flags.list": flags,
      "flags.toggle": (input: unknown) => {
        toggled = input;
        return { key: "new-ui", enabled: false };
      },
    });
    const { findByRole, user } = renderRoute("/acme/app/staging", { api });
    await findByRole("heading", { name: "Staging overview" });
    await user.keyboard("{Control>}k{/Control}");
    await user.type(await findByRole("combobox", { name: /Search pages/ }), "turn off");
    await user.click(await findByRole("option", { name: "Turn off flag new-ui in Staging" }));
    await waitFor(() =>
      expect(toggled).toEqual({ env_id: "env_staging", key: "new-ui", enabled: false }),
    );
  });

  it("asks before toggling in production", async () => {
    let calls = 0;
    const api = signedInApi(me(), {
      "flags.list": flags,
      "flags.toggle": () => {
        calls++;
        return {};
      },
    });
    const { findByRole, user } = renderRoute("/acme/app/production", { api });
    await findByRole("heading", { name: "Production overview" });
    await user.keyboard("{Control>}k{/Control}");
    await user.type(await findByRole("combobox", { name: /Search pages/ }), "turn on");
    await user.click(await findByRole("option", { name: "Turn on flag beta in Production" }));
    const dialog = await findByRole("alertdialog");
    expect(calls).toBe(0);
    await user.click(within(dialog).getByRole("button", { name: "Turn on" }));
    await waitFor(() => expect(calls).toBe(1));
  });

  it("g + key jumps to an area, ? opens the shortcut sheet", async () => {
    const { findByRole, user, router } = renderRoute("/acme/app/staging", { api: signedInApi() });
    await findByRole("heading", { name: "Staging overview" });
    await user.keyboard("gf");
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/staging/flags"));
    await user.keyboard("?");
    expect(await findByRole("dialog", { name: "Keyboard shortcuts" })).toBeTruthy();
  });
});

describe("sidebar (DESIGN.md Sidebar)", () => {
  const SECTIONS = "ket:nav:sections:mem_1";
  const PINS = "ket:nav:pins:mem_1:prj_app";
  const navOf = async (find: (role: string, o: { name: string }) => Promise<HTMLElement>) =>
    find("navigation", { name: "Main" });

  it("sections collapse and expand, and the choice persists per member", async () => {
    const first = renderRoute("/acme/app/staging", { api: signedInApi() });
    const nav = await navOf(first.findByRole);
    const people = within(nav).getByRole("button", { name: "People & data" });
    expect(people.getAttribute("aria-expanded")).toBe("false");
    expect(within(nav).queryByRole("link", { name: "Users" })).toBeNull();
    await first.user.click(people);
    expect(people.getAttribute("aria-expanded")).toBe("true");
    expect(within(nav).getByRole("link", { name: "Users" })).toBeTruthy();
    await first.user.click(within(nav).getByRole("button", { name: "Product analytics" }));
    expect(within(nav).queryByRole("link", { name: "Insights" })).toBeNull();
    expect(JSON.parse(localStorage.getItem(SECTIONS) ?? "{}")).toEqual({
      people: true,
      analytics: false,
    });
    first.unmount();

    const again = renderRoute("/acme/app/staging", { api: signedInApi() });
    const nav2 = await navOf(again.findByRole);
    expect(within(nav2).getByRole("link", { name: "Users" })).toBeTruthy();
    expect(within(nav2).queryByRole("link", { name: "Insights" })).toBeNull();
  });

  it("the section of the current page opens even when stored collapsed", async () => {
    localStorage.setItem(SECTIONS, JSON.stringify({ flags: false }));
    const { findByRole } = renderRoute("/acme/app/staging/flags", { api: signedInApi() });
    const nav = await navOf(findByRole);
    const link = within(nav).getByRole("link", { name: "Flags" });
    expect(link.getAttribute("aria-current")).toBe("page");
  });

  it("no nested rows: a sub-page marks its parent current and is a tab of its page", async () => {
    const { findByRole } = renderRoute("/acme/app/staging/deploy-requests", {
      api: signedInApi(),
    });
    const nav = await navOf(findByRole);
    expect(within(nav).queryByRole("link", { name: "Deploy requests" })).toBeNull();
    expect(within(nav).getByRole("link", { name: "Repository" }).getAttribute("aria-current")).toBe(
      "page",
    );
    // the page's tabs (outside the nav)
    expect(within(document.body).getByRole("link", { name: "Deploy requests" })).toBeTruthy();
    expect(within(document.body).getByRole("link", { name: "Code" })).toBeTruthy();
  });

  it("arrow keys move between rows; ArrowRight/ArrowLeft open and close a section", async () => {
    const { findByRole, user } = renderRoute("/acme/app/staging", { api: signedInApi() });
    const nav = await navOf(findByRole);
    within(nav).getByRole("link", { name: "Overview" }).focus();
    await user.keyboard("{ArrowDown}");
    const analytics = within(nav).getByRole("button", { name: "Product analytics" });
    expect(document.activeElement).toBe(analytics);
    await user.keyboard("{ArrowDown}");
    expect(document.activeElement).toBe(within(nav).getByRole("link", { name: "Insights" }));
    await user.keyboard("{ArrowUp}{ArrowLeft}");
    expect(analytics.getAttribute("aria-expanded")).toBe("false");
    // collapsed rows are skipped
    await user.keyboard("{ArrowDown}");
    expect(document.activeElement).toBe(within(nav).getByRole("button", { name: "People & data" }));
    await user.keyboard("{ArrowUp}{ArrowRight}");
    expect(analytics.getAttribute("aria-expanded")).toBe("true");
  });

  it("pins an item from its hover button and unpins it", async () => {
    const { findByRole, user } = renderRoute("/acme/app/staging", { api: signedInApi() });
    const nav = await navOf(findByRole);
    await user.click(within(nav).getByRole("button", { name: "Pin Web analytics" }));
    const pinned = within(nav).getByRole("button", { name: "Pinned" });
    expect(pinned).toBeTruthy();
    expect(within(nav).getAllByRole("link", { name: "Web analytics" })).toHaveLength(2);
    expect(JSON.parse(localStorage.getItem(PINS) ?? "[]")).toEqual([
      { path: "/web", label: "Web analytics" },
    ]);
    await user.click(within(nav).getAllByRole("button", { name: "Unpin Web analytics" })[0]);
    expect(within(nav).queryByRole("button", { name: "Pinned" })).toBeNull();
    expect(localStorage.getItem(PINS)).toBe("[]");
  });

  it("pins the current page from the top bar under its title, in every env", async () => {
    const { findByRole, user, router } = renderRoute("/acme/app/staging/jobs", {
      api: signedInApi(),
    });
    await findByRole("heading", { level: 1, name: "Jobs" });
    await user.click(await findByRole("button", { name: "Pin to sidebar" }));
    const nav = await navOf(findByRole);
    const pin = within(nav).getAllByRole("link", { name: "Jobs" })[0];
    expect(pin.getAttribute("href")).toBe("/acme/app/staging/jobs");
    await router.navigate({ href: "/acme/app/production" });
    await waitFor(() =>
      expect(within(nav).getAllByRole("link", { name: "Jobs" })[0].getAttribute("href")).toBe(
        "/acme/app/production/jobs",
      ),
    );
  });

  it("collapses to the rail: icon links keep their names, sections become flyouts", async () => {
    const { findByRole, user } = renderRoute("/acme/app/staging", { api: signedInApi() });
    const nav = await navOf(findByRole);
    await user.click(await findByRole("button", { name: "Collapse sidebar" }));
    expect(localStorage.getItem("ket:panel:sidebar")).toBe("rail");
    expect(await findByRole("button", { name: "Expand sidebar" })).toBeTruthy();
    expect(within(nav).getByRole("link", { name: "Overview" })).toBeTruthy();
    expect(within(nav).queryByRole("link", { name: "Insights" })).toBeNull();
    await user.click(within(nav).getByRole("button", { name: "Flags & experiments" }));
    const flags = await findByRole("menuitem", { name: /^Flags/ });
    expect(flags.getAttribute("href")).toBe("/acme/app/staging/flags");
  });

  it("the switcher searches every org's projects", async () => {
    const m = me({
      orgs: [
        org("acme", [project("app", [env("production", "production")])]),
        org("beta", [project("site", [env("dev", "development")])]),
      ],
    });
    const { findByRole, user, router } = renderRoute("/acme/app/production", {
      api: signedInApi(m),
    });
    await user.click(await findByRole("button", { name: "Project: APP" }));
    await user.type(await findByRole("combobox", { name: "Find a project" }), "site");
    await user.click(await findByRole("option", { name: "SITE" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/beta/site/dev"));
  });
});
