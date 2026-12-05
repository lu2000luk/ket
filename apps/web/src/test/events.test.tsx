import { act, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { renderRoute } from "@/test/render";
import { adaProfile, checkout, dataApi, inputs, WRITE } from "./data-fixtures";

const base = "/acme/app/production";

describe("/events/explore (events.list)", () => {
  it("lists events of the window and expands one", async () => {
    const api = dataApi({
      "events.list": () => ({ events: [checkout], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
    });
    const { findByRole, user } = renderRoute(`${base}/events/explore`, { api });
    const table = await findByRole("table", { name: "Event explorer" });
    expect(within(table).getByRole("link", { name: "u-ada" }).getAttribute("href")).toBe(
      `${base}/users/usr_ada`,
    );
    const first = inputs(api, "events.list")[0];
    expect(first).toMatchObject({ env_id: "env_production", limit: 100 });
    // the default window is the last 24 hours
    expect(Date.now() - Date.parse(String(first.since))).toBeLessThan(86_400_000 + 60_000);

    await user.click(within(table).getByRole("button", { name: /Details of checkout/ }));
    expect((await findByRole("tree", { name: "Details of checkout" })).textContent).toContain(
      "amount: 42",
    );
  });

  it("shows the event's user's platforms in the event sheet", async () => {
    const api = dataApi({
      "events.list": () => ({ events: [checkout], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
      "users.get": () => adaProfile,
    });
    const { findByRole, user } = renderRoute(`${base}/events/explore`, { api });
    const table = await findByRole("table", { name: "Event explorer" });
    await user.click(within(table).getByRole("button", { name: /Details of checkout/ }));
    const sheet = await findByRole("dialog");
    await waitFor(() => expect(sheet.textContent).toContain("User OS"));
    expect(sheet.textContent).toContain("iOSmacOSServer");
    expect(inputs(api, "users.get")[0]).toEqual({ env_id: "env_production", user_id: "usr_ada" });
  });

  it("derives the device facts from a raw user agent, flags the country and hides empty facts", async () => {
    const seeded = {
      ...checkout,
      os: null,
      country: null,
      properties: {
        ua: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
        $geo_country: "BR",
        device: { type: "mobile", language: "en-US" },
        lib: "ket-js",
      },
    };
    const api = dataApi({
      "events.list": () => ({ events: [seeded], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
    });
    const { findByRole, user } = renderRoute(`${base}/events/explore`, { api });
    const table = await findByRole("table", { name: "Event explorer" });
    await user.click(within(table).getByRole("button", { name: /Details of checkout/ }));
    const sheet = await findByRole("dialog");
    const text = sheet.textContent ?? "";
    expect(text).toContain("iOS 18.0");
    expect(text).toContain("Safari 18");
    expect(text).toContain("mobile · iPhone");
    expect(text).toContain("Brazil");
    expect(text).toContain("Safari 18 · iOS 18.0 · iPhone (mobile)");
    expect(text).toMatch(/language\W*en-US/);
    expect(text).not.toContain("App version");
  });

  it("shows a chosen context column and remembers it", async () => {
    const api = dataApi({
      "events.list": () => ({ events: [checkout], next: null }),
      "cohorts.list": () => ({ cohorts: [], next: null }),
    });
    const { findByRole, user } = renderRoute(`${base}/events/explore`, { api });
    await user.click(await findByRole("button", { name: "Columns" }));
    await user.click(await findByRole("menuitemcheckbox", { name: "OS" }));
    const table = await findByRole("table", { name: "Event explorer" });
    expect(within(table).getByRole("columnheader", { name: "OS" })).toBeTruthy();
    expect(JSON.parse(localStorage.getItem("ket:grid:events-explore") ?? "{}").columns).toEqual([
      "os",
    ]);
  });
});

describe("/events/live (events.tail)", () => {
  class FakeSource {
    static last: FakeSource | undefined;
    static opened = 0;
    listeners: Record<string, ((e: { data: string }) => void)[]> = {};
    onopen?: () => void;
    onerror?: () => void;
    closed = false;
    constructor(readonly url: string) {
      FakeSource.last = this;
      FakeSource.opened++;
    }
    addEventListener(type: string, fn: (e: { data: string }) => void) {
      this.listeners[type] = [...(this.listeners[type] ?? []), fn];
    }
    emit(type: string, data: unknown) {
      for (const fn of this.listeners[type] ?? []) fn({ data: JSON.stringify(data) });
    }
    close() {
      this.closed = true;
    }
  }

  afterEach(() => vi.unstubAllGlobals());

  it("streams rows, counts drops, pauses and filters on the server", async () => {
    vi.stubGlobal("EventSource", FakeSource);
    const { findByRole, findByText, queryByText, user } = renderRoute(`${base}/events/live`, {
      api: dataApi({}),
    });
    await findByRole("heading", { name: "Live events" });
    expect(FakeSource.last?.url).toBe("/api/v1/environments/env_production/events/tail");

    act(() =>
      FakeSource.last?.emit("rows", { rows: [checkout], dropped: 2, sampled_out: 0, seq: 0 }),
    );
    const table = await findByRole("table", { name: "Live events" });
    expect(within(table).getByText("checkout")).toBeTruthy();
    expect(await findByText(/2 dropped/)).toBeTruthy();

    await user.click(await findByRole("button", { name: "Pause" }));
    act(() =>
      FakeSource.last?.emit("rows", {
        rows: [{ ...checkout, uuid: "u2", event: "signup" }],
        dropped: 0,
        sampled_out: 0,
        seq: 1,
      }),
    );
    expect(await findByText(/1 rows shown.*/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Resume" }));
    expect(await findByText("signup")).toBeTruthy();

    const old = FakeSource.last;
    const opened = FakeSource.opened;
    await user.type(await findByRole("textbox", { name: "Event names" }), "signup");
    await waitFor(() => expect(FakeSource.last?.url).toContain("event%5B%5D=signup"));
    expect(old?.closed).toBe(true);
    // one reconnect once typing stops, not one per keystroke; the old filter's rows are cleared
    expect(FakeSource.opened - opened).toBe(1);
    await waitFor(() => expect(queryByText("checkout")).toBeNull());
  });
});

describe("definitions and properties", () => {
  const def = {
    name: "checkout",
    description: "Paid",
    tags: ["revenue"],
    verified: true,
    hidden: false,
    volume_30d: 1200,
    last_seen: "2026-03-04T10:00:00.000Z",
  };

  it("lists event definitions with links", async () => {
    const api = dataApi({ "events.list_definitions": () => ({ definitions: [def] }) });
    const { findByRole } = renderRoute(`${base}/events/definitions`, { api });
    const table = await findByRole("table", { name: "Event definitions" });
    expect(
      (await within(table).findByRole("link", { name: "checkout" })).getAttribute("href"),
    ).toBe(`${base}/events/definitions/checkout`);
    expect(within(table).getByText("1,200")).toBeTruthy();
  });

  it("saves a definition's description, tags and flags", async () => {
    let saved: unknown;
    const api = dataApi(
      {
        "events.get_definition": () => ({ definition: def, expected_properties: ["plan"] }),
        "events.list": () => ({ events: [checkout], next: null }),
        "events.update_definition": (i) => {
          saved = i;
          return { definition: def };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/events/definitions/checkout`, { api });
    const tags = await findByRole("textbox", { name: "Tags" });
    await user.clear(tags);
    await user.type(tags, "revenue, core");
    // the chip itself sets the option; the revealed switch is there to unset it
    await user.click(await findByRole("button", { name: "Add Hidden" }));
    expect((await findByRole("switch", { name: "hidden" })).getAttribute("aria-checked")).toBe(
      "true",
    );
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(saved).toEqual({
        project_id: "prj_app",
        name: "checkout",
        description: "Paid",
        tags: ["revenue", "core"],
        verified: true,
        hidden: true,
      }),
    );
    expect(inputs(api, "events.list")[0]).toMatchObject({ events: ["checkout"] });
  });

  it("sets who may send an event and shows rejections (owner feedback 2026-12-05)", async () => {
    let saved: unknown;
    const api = dataApi(
      {
        "events.get_definition": () => ({ definition: def, expected_properties: [] }),
        "events.list": () => ({ events: [], next: null }),
        "event_permissions.list": () => ({
          permissions: [
            {
              pattern: "check*",
              senders: ["server"],
              allow: [],
              schema: null,
              rate_limit: null,
              enabled: true,
            },
            // a non-$ glob never covers `checkout`'s built-in cousins, and a shorter glob loses
            {
              pattern: "*",
              senders: null,
              allow: [],
              schema: null,
              rate_limit: null,
              enabled: true,
            },
          ],
          next: null,
        }),
        "ingest.list_warnings": () => ({
          warnings: [
            { code: "event_forbidden", event: "checkout", count: 3 },
            { code: "event_rate_limited", event: "checkout", count: 2 },
          ],
        }),
        "event_permissions.set": (i) => {
          saved = i;
          return { permission: { ...(i as object), allow: [] } };
        },
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/events/definitions/checkout`, { api });
    const panel = await findByRole("region", { name: "Who can send" });
    expect(await within(panel).findByText("check*")).toBeTruthy();
    expect(within(panel).getByText("3")).toBeTruthy();
    expect(within(panel).getByText("2")).toBeTruthy();
    expect(inputs(api, "ingest.list_warnings")[0]).toMatchObject({
      env_id: "env_production",
      event: "checkout",
      code: ["event_forbidden", "event_schema_violation", "event_rate_limited"],
    });

    await user.click(within(panel).getByRole("checkbox", { name: "Client (publishable key)" }));
    await user.type(
      within(panel).getByRole("textbox", { name: "Only these senders" }),
      "key_1, nightly",
    );
    await user.type(within(panel).getByRole("textbox", { name: "Required properties" }), "plan");
    await user.click(within(panel).getByRole("button", { name: "Add property" }));
    await user.type(within(panel).getByRole("textbox", { name: "Property" }), "plan");
    await user.click(within(panel).getByRole("switch", { name: "Refuse properties not listed" }));
    await user.type(within(panel).getByRole("spinbutton", { name: "Rate limit" }), "10");
    await user.click(within(panel).getByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(saved).toEqual({
        project_id: "prj_app",
        pattern: "checkout",
        senders: ["server", "scripts", "dashboard", "imports", "krm"],
        allow: ["key_1", "nightly"],
        schema: { required: ["plan"], properties: { plan: "string" }, additional: false },
        rate_limit: { limit: 10, window_s: 60, by: "sender" },
        enabled: true,
      }),
    );
  });

  it("lists properties with their PII policy", async () => {
    const api = dataApi({
      "events.list_properties": () => ({
        properties: [{ key: "email", type: "string", pii: "hash", description: null, tags: [] }],
      }),
    });
    const { findByRole } = renderRoute(`${base}/properties`, { api });
    const table = await findByRole("table", { name: "Properties" });
    expect(await within(table).findByText("email")).toBeTruthy();
    expect(within(table).getByText("Hash at ingest")).toBeTruthy();
  });

  it("asks before changing a PII policy", async () => {
    const api = dataApi(
      {
        "events.list_properties": () => ({
          properties: [{ key: "email", type: "string", pii: null, description: null, tags: [] }],
        }),
        "events.update_property": (i) => ({ ...i }),
      },
      WRITE,
    );
    const { findByRole, user } = renderRoute(`${base}/properties`, { api });
    await user.click(await findByRole("combobox", { name: "PII policy of email" }));
    await user.click(await findByRole("option", { name: "Drop at ingest" }));
    const dialog = await findByRole("alertdialog");
    expect(dialog.textContent).toContain("cannot be recovered");
    expect(inputs(api, "events.update_property")).toEqual([]);
    await user.click(within(dialog).getByRole("button", { name: "Change policy" }));
    await waitFor(() =>
      expect(inputs(api, "events.update_property")[0]).toMatchObject({ key: "email", pii: "drop" }),
    );
  });

  it("lists ingestion warnings with their sample", async () => {
    const api = dataApi({
      "ingest.list_warnings": () => ({
        warnings: [
          {
            code: "old_timestamp",
            event: "checkout",
            count: 3,
            libs: ["ket-js"],
            first_seen: "2026-03-04T09:00:00.000Z",
            last_seen: "2026-03-04T10:00:00.000Z",
            sample: '{"event":"checkout"}',
          },
        ],
      }),
    });
    const { findByRole, user } = renderRoute(`${base}/events/warnings`, { api });
    const table = await findByRole("table", { name: "Ingestion warnings" });
    expect(await within(table).findByText("old_timestamp")).toBeTruthy();
    await user.click(within(table).getByRole("button", { name: "Latest sample of old_timestamp" }));
    // the sample opens in a drawer, pretty-printed
    expect((await findByRole("tree", { name: "Sample" })).textContent).toContain(
      'event: "checkout"',
    );
  });
});
