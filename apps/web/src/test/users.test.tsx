import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError } from "@/lib/api";
import { renderRoute } from "@/test/render";
import { ada, adaProfile, checkout, dataApi, inputs, WRITE } from "./data-fixtures";

const base = "/acme/app/production";

describe("/users (users.list)", () => {
  it("lists users by label, links the user page and searches on the server", async () => {
    const api = dataApi({
      "users.list": (i) => ({ users: i.search === "nobody" ? [] : [ada], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
    });
    const { findByRole, findByText, user } = renderRoute(`${base}/users`, { api });
    const table = await findByRole("table", { name: "Users" });
    const link = within(table).getByRole("link", { name: "u-ada" });
    expect(link.getAttribute("href")).toBe(`${base}/users/usr_ada`);
    expect(inputs(api, "users.list")[0]).toEqual({ env_id: "env_production", limit: 100 });

    await user.type(await findByRole("searchbox", { name: "Search users" }), "nobody");
    expect(await findByText("No users match.")).toBeTruthy();
    expect(inputs(api, "users.list").at(-1)).toMatchObject({ search: "nobody" });
  });

  it("filters by a user property and saves the filter as a dynamic cohort", async () => {
    let created: Record<string, unknown> | undefined;
    const api = dataApi(
      {
        "users.list": () => ({ users: [ada], next: null }),
        "cohorts.list": () => ({ cohorts: [], next: null }),
        "cohorts.create": (i) => {
          created = i;
          return { id: "coh_1", name: i.name, kind: "dynamic", definition: i.definition };
        },
        "cohorts.get": () => ({ id: "coh_1", name: "Pro", kind: "dynamic", definition: {} }),
        "cohorts.size_history": () => ({ points: [] }),
        "cohorts.members": () => ({ members: [], next: null }),
      },
      WRITE,
    );
    const { findByRole, user, router } = renderRoute(`${base}/users`, { api });
    await findByRole("table", { name: "Users" });
    await user.click(await findByRole("button", { name: "Add rule" }));
    await user.type(await findByRole("textbox", { name: "Property of rule 1" }), "plan");
    await user.type(await findByRole("textbox", { name: "Value of rule 1" }), "pro");
    await waitFor(() =>
      expect(inputs(api, "users.list").at(-1)).toMatchObject({
        filters: [{ scope: "user", prop: "plan", op: "eq", value: "pro" }],
      }),
    );

    await user.click(await findByRole("button", { name: "Save as cohort" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Pro");
    await user.click(within(dialog).getByRole("button", { name: "Create cohort" }));
    await waitFor(() => expect(router.state.location.pathname).toBe(`${base}/cohorts/coh_1`));
    expect(created).toMatchObject({
      project_id: "prj_app",
      name: "Pro",
      kind: "dynamic",
      definition: {
        match: "all",
        rules: [{ scope: "user", prop: "plan", op: "eq", value: "pro" }],
      },
    });
  });

  it("is a no-access state without users:read", async () => {
    const api = dataApi({}, ["events:read"]);
    const { findByText } = renderRoute(`${base}/users`, { api });
    expect(await findByText("No access")).toBeTruthy();
    expect(inputs(api, "users.list")).toEqual([]);
  });
});

describe("/users/$userId", () => {
  const ops = {
    "users.get": () => adaProfile,
    "users.devices": () => ({
      devices: [
        {
          device_id: "dev-1",
          first_seen: "2026-03-01T10:00:00.000Z",
          last_seen: "2026-03-04T10:00:00.000Z",
          event_count: 12,
          os: "iOS",
          os_version: "19.1",
          browser: null,
          device_type: "mobile",
          device_model: "iPhone",
          app_version: "2.1.0",
        },
      ],
    }),
    "users.event_counts": () => ({
      events: [{ event: "checkout", count: 4, last_day: "2026-03-04" }],
      daily: [{ day: "2026-03-04", count: 4 }],
    }),
    "users.timeline": () => ({ events: [checkout], next: null }),
    "users.kv_list": () => ({
      entries: [{ key: "onboarded", value: true, version: 3, expires_at: null }],
      next: null,
    }),
    "flags.list_user_overrides": () => ({
      user_id: "usr_ada",
      overrides: [
        { flag_key: "new-ui", variant: "on", expires_at: null, set_at: 1, source: "member:mem_1" },
      ],
    }),
    "flags.list": () => ({
      flags: [{ key: "new-ui", name: "New UI", variants: [{ key: "on" }, { key: "off" }] }],
      next: null,
    }),
  };

  it("shows the profile, properties, devices and activity", async () => {
    const api = dataApi(ops);
    const { findByRole, findByText } = renderRoute(`${base}/users/usr_ada`, { api });
    expect(await findByRole("heading", { name: "u-ada" })).toBeTruthy();
    expect(await findByText("ada@example.com")).toBeTruthy();
    const devices = await findByRole("table", { name: "Devices and OSes" });
    expect(within(devices).getByText("iOS 19.1")).toBeTruthy();
    const counts = await findByRole("table", { name: "Events by name" });
    expect(within(counts).getByText("checkout")).toBeTruthy();
    // the chart's numbers are in its accessible table
    expect(await findByRole("table", { name: "Events per day" })).toBeTruthy();
    // read-only member: no edit button
    expect(document.body.textContent).not.toContain("Edit properties");
  });

  it("edits a property through users.set_properties", async () => {
    let sent: Record<string, unknown> | undefined;
    const api = dataApi(
      {
        ...ops,
        "users.set_properties": (i) => {
          sent = i;
          return { accepted: 1, rejected: [] };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("button", { name: "Edit properties" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Property"), "seats");
    await user.type(within(dialog).getByRole("textbox", { name: "Value" }), "5");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(sent).toEqual({ env_id: "env_production", app_user_id: "u-ada", set: { seats: 5 } }),
    );
  });

  it("lists the timeline", async () => {
    const api = dataApi(ops);
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "Events" }));
    const table = await findByRole("table", { name: "Events timeline" });
    expect(within(table).getByText("checkout")).toBeTruthy();
    await user.click(within(table).getByRole("button", { name: /Details of checkout/ }));
    expect(await findByRole("region", { name: "Details of checkout" })).toBeTruthy();
    expect(inputs(api, "users.timeline")[0]).toEqual({
      env_id: "env_production",
      user_id: "usr_ada",
      limit: 100,
    });
  });

  it("unmerges a merged identity after confirming", async () => {
    let unmerged: unknown;
    const api = dataApi(
      {
        ...ops,
        "users.unmerge": (i) => {
          unmerged = i;
          return { user_id: "usr_anon", merged_into: "usr_ada", events_restored: true };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "Identities" }));
    const merged = await findByRole("table", { name: "Merged identities" });
    expect(within(merged).getByText("anon-2")).toBeTruthy();
    await user.click(within(merged).getByRole("button", { name: "Unmerge usr_anon" }));
    const confirm = await findByRole("alertdialog");
    await user.click(within(confirm).getByRole("button", { name: "Unmerge" }));
    await waitFor(() =>
      expect(unmerged).toEqual({ env_id: "env_production", user_id: "usr_anon" }),
    );
  });

  it("edits a User Store key with compare-and-set on its version", async () => {
    let set: unknown;
    const api = dataApi(
      {
        ...ops,
        "users.kv_set": (i) => {
          set = i;
          return { key: "onboarded", value: false, version: 4, expires_at: null };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "User Store" }));
    const table = await findByRole("table", { name: "User Store" });
    await user.click(within(table).getByRole("button", { name: "Edit key onboarded" }));
    const dialog = await findByRole("dialog");
    const value = within(dialog).getByRole("textbox", { name: "Value (JSON)" });
    await user.clear(value);
    await user.type(value, "false");
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(set).toEqual({
        env_id: "env_production",
        user_id: "usr_ada",
        key: "onboarded",
        value: false,
        if_match: 3,
      }),
    );
  });

  it("edits a computed value inline; Escape cancels and focus returns to the edit button", async () => {
    const api = dataApi(
      {
        ...ops,
        "computed.list": () => ({ definitions: [{ key: "ltv", scope: "user" }], next: null }),
        "computed.get": () => ({ value: 12, updated_at: null, version: 1 }),
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "Computed values" }));
    const edit = await findByRole("button", { name: "Edit ltv" });
    await user.click(edit);
    const field = await findByRole("textbox", { name: "Value of ltv" });
    expect(document.activeElement).toBe(field);
    await user.keyboard("{Escape}");
    const back = await findByRole("button", { name: "Edit ltv" });
    await waitFor(() => expect(document.activeElement).toBe(back));
  });

  it("offers no edit or delete on reserved $ keys", async () => {
    const api = dataApi(
      {
        ...ops,
        "users.kv_list": () => ({
          entries: [{ key: "$consent", value: true, version: 1, expires_at: null }],
          next: null,
        }),
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "User Store" }));
    const table = await findByRole("table", { name: "User Store" });
    expect(within(table).getByText("$consent")).toBeTruthy();
    expect(within(table).queryByRole("button", { name: /key \$consent/ })).toBeNull();
  });

  it("shows and clears per-user flag overrides", async () => {
    let cleared: unknown;
    const api = dataApi(
      {
        ...ops,
        "flags.clear_user_override": (i) => {
          cleared = i;
          return { flag_key: "new-ui", variant: null, user_id: "usr_ada" };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/users/usr_ada`, { api });
    await user.click(await findByRole("tab", { name: "Flags" }));
    const table = await findByRole("table", { name: "Flag overrides" });
    expect(within(table).getByText("new-ui")).toBeTruthy();
    await user.click(within(table).getByRole("button", { name: "Clear the override of new-ui" }));
    await waitFor(() =>
      expect(cleared).toEqual({ env_id: "env_production", key: "new-ui", user_id: "usr_ada" }),
    );
  });

  it("a user without a profile still opens its User Store", async () => {
    const api = dataApi({
      ...ops,
      "users.get": () => {
        throw new ApiError(404, "not_found", "user not found");
      },
    });
    const { findByRole } = renderRoute(`${base}/users/usr_kv_only`, { api });
    expect(await findByRole("heading", { name: "usr_kv_only" })).toBeTruthy();
  });
});
