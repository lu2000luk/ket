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

  it("pages of later steps show a placeholder inside the shell", async () => {
    const { findByText } = renderRoute("/acme/app/production/behavior", { api: signedInApi() });
    expect(await findByText("Behavior spaces is not available yet")).toBeTruthy();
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
    await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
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
