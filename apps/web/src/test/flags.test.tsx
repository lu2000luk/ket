// Flag screens (#102) against a mocked API client: list, create, targeting with KEX validation, dry run and save,
// variants, settings, history, environments, test and usage.
import { act, waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput, OpName } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { me, mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

function flag(over: Partial<EnvFlag> = {}): EnvFlag {
  return {
    id: "flg_1",
    project_id: "prj_app",
    key: "new-ui",
    name: "New UI",
    description: null,
    value_type: "boolean",
    variants: [
      { key: "off", value: false },
      { key: "on", value: true },
    ],
    value_schema: null,
    enum_values: null,
    lifecycle: "temporary",
    owner_member_id: null,
    tags: ["web"],
    expires_on: null,
    client_visible: true,
    archived_at: null,
    updated_at: "2026-11-20T10:00:00Z",
    env_id: "env_staging",
    version: 3,
    enabled: true,
    off_variant: "off",
    default_serve: { variant: "off" },
    rules: [],
    targets: {},
    prerequisites: [],
    bucket_by: "user",
    track_exposures: true,
    hook_enabled: false,
    allow_user_overrides: false,
    allow_script_control: false,
    locality: "local",
    updated_by: "mem_1",
    ...over,
  };
}

type Handlers = Partial<Record<OpName, (input: OpInput) => unknown>>;

function api(ops: Handlers = {}) {
  return mockApi({
    requests: signedIn(me()),
    ops: {
      "flags.get": (i) => flag({ env_id: String(i.env_id) }),
      "flags.list": () => ({ flags: [flag()], next: null }),
      "flags.stale_report": () => ({ flags: [] }),
      ...ops,
    },
  });
}

const callsOf = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).map((c) => c.input as Record<string, unknown>);

describe("flags list (08 §2.5 /flags)", () => {
  it("shows flags with their state per env and toggles one in this env", async () => {
    const a = api({
      "flags.list": (i) => ({
        flags: [flag({ enabled: i.env_id === "env_staging" })],
        next: null,
      }),
      "flags.stale_report": () => ({ flags: [{ key: "new-ui", status: "stale" }] }),
      "flags.toggle": (i) => flag({ enabled: i.enabled as boolean }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags", { api: a });
    const table = await findByRole("table", { name: "Flags" });
    expect(await within(table).findByRole("link", { name: /New UI/ })).toBeTruthy();
    expect(await within(table).findByText("Stale")).toBeTruthy();
    // production column: off there
    expect(await within(table).findByText("Off")).toBeTruthy();
    await user.click(within(table).getByRole("switch", { name: "new-ui in Staging" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.toggle")).toEqual([
        { env_id: "env_staging", key: "new-ui", enabled: false },
      ]),
    );
  });

  it("filters remote config and searches on the server", async () => {
    // the server's q and value_type (search reaches flags past the loaded pages)
    const all = [flag(), flag({ key: "pricing", name: "Pricing", value_type: "json" })];
    const a = api({
      "flags.list": (i) => {
        const flags = all.filter(
          (f) =>
            (!i.q || `${f.key} ${f.name}`.toLowerCase().includes(String(i.q))) &&
            (!i.value_type || f.value_type === i.value_type),
        );
        return { flags, next: null, total: flags.length };
      },
    });
    const { findByRole, user, router } = renderRoute("/acme/app/staging/flags", { api: a });
    const table = await findByRole("table", { name: "Flags" });
    await user.type(await findByRole("searchbox", { name: "Search flags" }), "pric");
    await waitFor(() => expect(within(table).queryByText("New UI")).toBeNull());
    expect(callsOf(a, "flags.list").some((c) => c.q === "pric" && c.env_id === "env_staging")).toBe(
      true,
    );
    await user.click(await findByRole("tab", { name: "Remote config" }));
    await waitFor(() => expect(router.state.location.search).toEqual({ view: "config" }));
    expect(await findByRole("table", { name: "Remote config" })).toBeTruthy();
    await waitFor(() =>
      expect(callsOf(a, "flags.list").some((c) => c.value_type === "json")).toBe(true),
    );
  });

  it("creates a flag and opens it", async () => {
    const a = api({
      "flags.create": (i) => ({ ...flag(), key: i.key, name: i.name }),
    });
    const { findByRole, user, router } = renderRoute("/acme/app/staging/flags", { api: a });
    await user.click(await findByRole("button", { name: "New flag" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Name"), "Dark Mode");
    expect((within(dialog).getByLabelText("Key") as HTMLInputElement).value).toBe("dark-mode");
    await user.click(within(dialog).getByRole("button", { name: "Create flag" }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/staging/flags/dark-mode"),
    );
    expect(callsOf(a, "flags.create")[0]).toMatchObject({
      project_id: "prj_app",
      key: "dark-mode",
      name: "Dark Mode",
      value_type: "boolean",
      lifecycle: "temporary",
      client_visible: true,
    });
  });

  it("opens the Key field when the name derives no valid key, and a chip sets its option", async () => {
    const a = api({
      "flags.create": (i) => ({ ...flag(), key: i.key, name: i.name }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags", { api: a });
    await user.click(await findByRole("button", { name: "New flag" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("Name"), "日本語");
    const key = within(dialog).getByRole("textbox", { name: "Key" });
    expect(key.getAttribute("aria-invalid")).toBe("true");
    expect(within(dialog).queryByRole("button", { name: "Add Key" })).toBeNull();
    expect(within(dialog).getByRole("button", { name: "Create flag" })).toHaveProperty(
      "disabled",
      true,
    );
    await user.type(key, "jp");
    await user.click(within(dialog).getByRole("button", { name: "Add Permanent (never stale)" }));
    await user.click(within(dialog).getByRole("button", { name: "Add Server only" }));
    await user.click(within(dialog).getByRole("button", { name: "Create flag" }));
    await waitFor(() => expect(callsOf(a, "flags.create")[0]).toBeTruthy());
    expect(callsOf(a, "flags.create")[0]).toMatchObject({
      key: "jp",
      lifecycle: "permanent",
      client_visible: false,
    });
  });

  it("lists stale flags and archives one", async () => {
    const a = api({
      "flags.stale_report": () => ({
        flags: [
          {
            key: "old",
            status: "stale",
            lifecycle: "temporary",
            exposures_30d: 0,
            dominant_variant: null,
            last_change_at: "2026-01-01T00:00:00Z",
            code_refs: 0,
            safe_to_archive: true,
            no_data: false,
          },
        ],
      }),
      "flags.archive": () => flag({ key: "old" }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags?view=stale", { api: a });
    const table = await findByRole("table", { name: "Stale report" });
    expect(await within(table).findByText("Safe to archive")).toBeTruthy();
    expect(callsOf(a, "flags.stale_report").at(-1)).toEqual({
      project_id: "prj_app",
      status: "stale",
    });
    await user.click(within(table).getByRole("button", { name: "Archive old" }));
    const dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Archive" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.archive")).toEqual([{ project_id: "prj_app", key: "old" }]),
    );
  });
});

describe("flag targeting (05 §4.4)", () => {
  it("adds a KEX rule, validates it, reviews the dry run and saves only the change", async () => {
    const a = api({
      "flags.validate_expression": (i) => ({
        valid: true,
        locality: "local",
        errors: [],
        cohorts: [],
        kir: ["v", String(i.expression)],
      }),
      "flags.dry_run": () => ({
        changes: { rules: [[], [{ id: "r1" }]] },
        changed: 1,
        samples: [
          {
            app_user_id: "u_1",
            before: { variant: "off", reason: "DEFAULT", value: false },
            after: { variant: "on", reason: "TARGETING_MATCH", value: true },
            changed: true,
          },
        ],
      }),
      "flags.update": (i) => flag({ version: 4, rules: i.rules as EnvFlag["rules"] }),
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Add rule" }));
    await user.type(
      await findByRole("textbox", { name: "Condition of Rule 1" }),
      'user.props.plan == "pro"',
    );
    expect(await findByText("Valid")).toBeTruthy();
    expect(callsOf(a, "flags.validate_expression").at(-1)).toEqual({
      project_id: "prj_app",
      expression: 'user.props.plan == "pro"',
    });
    await user.click(await findByRole("button", { name: "Review and save" }));
    const dialog = await findByRole("dialog");
    expect(await within(dialog).findByRole("table", { name: "Changed fields" })).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Add Check samples" }));
    await user.type(within(dialog).getByLabelText("Sample users"), "u_1");
    await user.click(within(dialog).getByRole("button", { name: "Check samples" }));
    expect(
      await within(dialog).findByRole("table", { name: "Samples before and after" }),
    ).toBeTruthy();
    expect(callsOf(a, "flags.dry_run").at(-1)).toMatchObject({
      env_id: "env_staging",
      key: "new-ui",
      app_user_ids: ["u_1"],
      changes: { rules: [{ id: "r1", expr: 'user.props.plan == "pro"', serve: "on" }] },
    });
    await user.click(within(dialog).getByRole("button", { name: "Save to Staging" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.update")).toEqual([
        {
          env_id: "env_staging",
          key: "new-ui",
          expected_version: 3,
          rules: [{ id: "r1", expr: 'user.props.plan == "pro"', serve: "on" }],
        },
      ]),
    );
  });

  it("shows a KEX error with its position and blocks saving", async () => {
    const a = api({
      "flags.validate_expression": () => ({
        valid: false,
        locality: null,
        errors: [{ line: 1, col: 6, message: "unexpected end", hint: "close the string" }],
      }),
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: a,
    });
    await user.click(await findByRole("button", { name: "Add rule" }));
    await user.type(await findByRole("textbox", { name: "Condition of Rule 1" }), 'a == "');
    expect(await findByText(/Line 1, column 6: unexpected end — close the string/)).toBeTruthy();
    expect((await findByRole("button", { name: "Review and save" })).hasAttribute("disabled")).toBe(
      true,
    );
  });

  it("edits the default rollout and checks the weights", async () => {
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: api(),
    });
    await user.click(await findByRole("radio", { name: "A percentage rollout" }));
    const weight = await findByRole("spinbutton", { name: "Weight of on in Default rule" });
    expect((weight as HTMLInputElement).value).toBe("50");
    await user.clear(weight);
    await user.type(weight, "10");
    expect(await findByText("Total 60% (must be 100%)")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Split evenly" }));
    expect(await findByText("Total 100% (must be 100%)")).toBeTruthy();
  });

  it("keeps a dirty draft on a newer version and carries only its changes over", async () => {
    let current = flag();
    const a = api({
      "flags.get": () => current,
      "flags.validate_expression": () => ({ valid: true, locality: "local", errors: [] }),
      "flags.dry_run": () => ({ changes: {}, samples: [], changed: 0 }),
      "flags.update": () => flag({ version: 6 }),
    });
    const { findByRole, findByText, queryByText, user, queryClient } = renderRoute(
      "/acme/app/staging/flags/new-ui",
      { api: a },
    );
    await user.click(await findByRole("switch", { name: /Track exposures/ }));
    // the kill switch elsewhere bumps the version only: rebased silently
    current = flag({ version: 4, enabled: false });
    await act(() => queryClient.invalidateQueries({ queryKey: ["flags.get"] }));
    expect(await findByText("version 4")).toBeTruthy();
    expect(queryByText("This flag changed")).toBeNull();
    // a rule saved elsewhere: the draft is kept, saving waits for a choice
    current = flag({ version: 5, rules: [{ id: "r1", expr: "true", serve: "on" }] });
    await act(() => queryClient.invalidateQueries({ queryKey: ["flags.get"] }));
    expect(await findByText("This flag changed")).toBeTruthy();
    expect((await findByRole("button", { name: "Review and save" })).hasAttribute("disabled")).toBe(
      true,
    );
    await user.click(await findByRole("button", { name: "Keep my edits" }));
    await waitFor(() => expect(queryByText("This flag changed")).toBeNull());
    await user.click(await findByRole("button", { name: "Review and save" }));
    const dialog = await findByRole("dialog");
    const save = within(dialog).getByRole("button", { name: "Save to Staging" });
    await waitFor(() => expect(save.hasAttribute("disabled")).toBe(false));
    await user.click(save);
    await waitFor(() =>
      expect(callsOf(a, "flags.update")).toEqual([
        { env_id: "env_staging", key: "new-ui", expected_version: 5, track_exposures: false },
      ]),
    );
  });

  it("waits for the dry run before the save can be confirmed", async () => {
    const a = api({ "flags.dry_run": () => new Promise(() => {}) });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    await user.click(await findByRole("switch", { name: /Track exposures/ }));
    await user.click(await findByRole("button", { name: "Review and save" }));
    const dialog = await findByRole("dialog");
    expect(
      within(dialog).getByRole("button", { name: "Save to Staging" }).hasAttribute("disabled"),
    ).toBe(true);
  });

  it("asks before leaving with unsaved targeting edits", async () => {
    const { findByRole, user, router } = renderRoute("/acme/app/staging/flags/new-ui", {
      api: api(),
    });
    await user.click(await findByRole("switch", { name: /Track exposures/ }));
    await user.click(await findByRole("link", { name: "Variants" }));
    let dialog = await findByRole("alertdialog");
    expect(within(dialog).getByText("Leave without saving?")).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Keep editing" }));
    expect(router.state.location.pathname).toBe("/acme/app/staging/flags/new-ui");
    await user.click(await findByRole("link", { name: "Variants" }));
    dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Discard and leave" }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/acme/app/staging/flags/new-ui/variants"),
    );
  });

  it("is read-only without flags:write", async () => {
    const m = me();
    m.orgs[0].projects[0].permissions = ["flags:read"];
    const a = mockApi({
      requests: signedIn(m),
      ops: { "flags.get": () => flag(), "flags.list": () => ({ flags: [], next: null }) },
    });
    const { findByRole, queryByRole } = renderRoute("/acme/app/staging/flags/new-ui", { api: a });
    const sw = await findByRole("switch", { name: /On in Staging/ });
    expect(sw.getAttribute("aria-disabled") === "true" || sw.hasAttribute("data-disabled")).toBe(
      true,
    );
    expect(queryByRole("region", { name: "Unsaved changes" })).toBeNull();
  });

  it("flips the kill switch without a dialog in production", async () => {
    const a = api({ "flags.toggle": () => flag({ enabled: false }) });
    const { findByRole, user } = renderRoute("/acme/app/production/flags/new-ui", { api: a });
    await user.click(await findByRole("switch", { name: /On in Production/ }));
    await waitFor(() =>
      expect(callsOf(a, "flags.toggle")).toEqual([
        { env_id: "env_production", key: "new-ui", enabled: false },
      ]),
    );
  });
});

describe("flag definition", () => {
  it("edits string variants and saves them", async () => {
    const a = api({
      "flags.get": () =>
        flag({
          value_type: "string",
          variants: [
            { key: "control", value: "Buy" },
            { key: "treatment", value: "Get it" },
          ],
          off_variant: "control",
          default_serve: { variant: "control" },
        }),
      "flags.update_definition": (i) => flag({ variants: i.variants as EnvFlag["variants"] }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui/variants", { api: a });
    const value = await findByRole("textbox", { name: "Value of Variant 2" });
    await user.clear(value);
    await user.type(value, "Grab it");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.update_definition")).toEqual([
        {
          project_id: "prj_app",
          key: "new-ui",
          variants: [
            { key: "control", value: "Buy" },
            { key: "treatment", value: "Grab it" },
          ],
        },
      ]),
    );
  });

  it("asks before removing a variant", async () => {
    const a = api({
      "flags.get": () =>
        flag({
          value_type: "json",
          variants: [
            { key: "a", value: { x: 1 } },
            { key: "b", value: { x: 2 } },
          ],
        }),
      "flags.update_definition": () => flag(),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui/variants", { api: a });
    await user.click(await findByRole("button", { name: "Remove Variant 2" }));
    await user.click(await findByRole("button", { name: "Save" }));
    const dialog = await findByRole("alertdialog");
    expect(within(dialog).getByText(/Variants b are removed/)).toBeTruthy();
    await user.click(within(dialog).getByRole("button", { name: "Remove variants" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.update_definition")[0]).toMatchObject({
        variants: [{ key: "a", value: { x: 1 } }],
      }),
    );
  });

  it("forgets the validity of a removed variant", async () => {
    const a = api({
      "flags.get": () => flag({ value_type: "json", variants: [{ key: "a", value: { x: 1 } }] }),
      "flags.update_definition": () => flag(),
    });
    const { findByRole, findByText, queryByText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/variants",
      { api: a },
    );
    await user.click(await findByRole("button", { name: "Add variant" }));
    const value = await findByRole("textbox", { name: "Value of Variant 2" });
    await user.clear(value);
    await user.type(value, "{{");
    expect(await findByText(/A variant value does not match the flag type/)).toBeTruthy();
    await user.click(await findByRole("button", { name: "Remove Variant 2" }));
    await waitFor(() =>
      expect(queryByText(/A variant value does not match the flag type/)).toBeNull(),
    );
    expect((await findByRole("button", { name: "Save" })).hasAttribute("disabled")).toBe(false);
  });

  it("clears owner and expiry explicitly", async () => {
    const a = api({
      "flags.get": () =>
        flag({ owner_member_id: "mem_9", expires_on: "2027-01-01", description: "Old" }),
      "flags.update_definition": () => flag(),
    });
    const { findByRole, findByLabelText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/settings",
      { api: a },
    );
    await user.clear(await findByLabelText("Owner"));
    await user.clear(await findByLabelText("Expires on"));
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() => expect(callsOf(a, "flags.update_definition")).toHaveLength(1));
    const sent = callsOf(a, "flags.update_definition")[0];
    expect(sent.clear).toEqual(["owner_member_id", "expires_on"]);
    expect(sent).not.toHaveProperty("owner_member_id");
    expect(sent).not.toHaveProperty("expires_on");
    expect(sent.description).toBe("Old");
  });

  it("saves settings and archives", async () => {
    const a = api({
      "flags.update_definition": () => flag(),
      "flags.archive": () => flag({ archived_at: "2026-11-22T00:00:00Z" }),
    });
    const { findByRole, findByLabelText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/settings",
      { api: a },
    );
    await user.click(await findByRole("button", { name: "Me" }));
    await user.clear(await findByLabelText("Tags"));
    await user.type(await findByLabelText("Tags"), "web, beta");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.update_definition")[0]).toMatchObject({
        project_id: "prj_app",
        key: "new-ui",
        name: "New UI",
        tags: ["web", "beta"],
        owner_member_id: "mem_1",
      }),
    );
    await user.click(await findByRole("button", { name: "Archive" }));
    const dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Archive" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.archive")).toEqual([{ project_id: "prj_app", key: "new-ui" }]),
    );
  });
});

describe("history, environments, test and usage", () => {
  it("diffs a revision and restores it after a dry run", async () => {
    const a = api({
      "flags.list_revisions": () => ({
        revisions: [3, 2, 1].map((v) => ({
          version: v,
          env_id: "env_staging",
          actor_kind: "member",
          actor_id: "mem_1",
          comment: null,
          created_at: "2026-11-20T10:00:00Z",
          state: null,
        })),
      }),
      "flags.diff": () => ({ changes: { enabled: [false, true] } }),
      "flags.dry_run": () => ({ changes: { enabled: [true, false] }, samples: [], changed: 0 }),
      "flags.restore_revision": () => flag({ version: 4 }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui/history", { api: a });
    await user.click(await findByRole("button", { name: /^More actions v?2/ }));
    await user.click(await findByRole("menuitem", { name: /^Changes/ }));
    const diff = await findByRole("table", { name: "Revision changes" });
    expect(within(diff).getByText("enabled")).toBeTruthy();
    expect(callsOf(a, "flags.diff").at(-1)).toEqual({
      env_id: "env_staging",
      key: "new-ui",
      to_version: 2,
    });
    await user.click(await findByRole("button", { name: /^More actions v?2/ }));
    await user.click(await findByRole("menuitem", { name: /^Restore/ }));
    const dialog = await findByRole("dialog");
    await within(dialog).findByRole("table", { name: "Changed fields" });
    expect(callsOf(a, "flags.dry_run").at(-1)).toMatchObject({ revision: 2 });
    await user.click(within(dialog).getByRole("button", { name: "Restore" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.restore_revision")).toEqual([
        { env_id: "env_staging", key: "new-ui", version: 2 },
      ]),
    );
  });

  it("compares and copies state between environments", async () => {
    const a = api({
      "flags.diff": () => ({ changes: { enabled: [true, false] } }),
      "flags.dry_run": () => ({ changes: {}, samples: [], changed: 0 }),
      "flags.copy_state": () => flag(),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui/environments", {
      api: a,
    });
    const table = await findByRole("table", { name: "State per environment" });
    const menu = /^More actions Production/;
    await user.click(await within(table).findByRole("button", { name: menu }));
    await user.click(await findByRole("menuitem", { name: /^Compare/ }));
    expect(await findByRole("table", { name: "Staging compared with Production" })).toBeTruthy();
    expect(callsOf(a, "flags.diff").at(-1)).toMatchObject({ other_env_id: "env_production" });
    await user.click(within(table).getByRole("button", { name: menu }));
    await user.click(await findByRole("menuitem", { name: "Copy here" }));
    const dialog = await findByRole("dialog");
    await user.click(await within(dialog).findByRole("button", { name: "Copy here" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.copy_state")).toEqual([
        { env_id: "env_staging", key: "new-ui", from_env_id: "env_production" },
      ]),
    );
  });

  it("explains the flag for a user step by step", async () => {
    const a = api({
      "flags.explain": () => ({
        key: "new-ui",
        reason: "TARGETING_MATCH",
        variant: "on",
        value: true,
        rule_id: "r1",
        version: 3,
        steps: [
          { step: "enabled", outcome: "pass" },
          { step: "rule", id: "r1", outcome: "match" },
        ],
      }),
    });
    const { findByRole, findByLabelText, user } = renderRoute(
      "/acme/app/staging/flags/new-ui/explain",
      { api: a },
    );
    expect(await findByRole("heading", { name: "Nothing evaluated yet" })).toBeTruthy();
    await user.type(await findByLabelText("App user id"), "u_42");
    await user.click(await findByRole("button", { name: "Explain" }));
    const steps = await findByRole("list", { name: "Evaluation steps" });
    expect(within(steps).getByText("match")).toBeTruthy();
    expect(callsOf(a, "flags.explain")).toEqual([
      { env_id: "env_staging", key: "new-ui", app_user_id: "u_42" },
    ]);
  });

  it("lists, sets and removes per-user overrides", async () => {
    const a = api({
      "flags.get": () => flag({ allow_user_overrides: true }),
      "flags.list_flag_overrides": () => ({
        flag_key: "new-ui",
        allow_user_overrides: true,
        overrides: [
          {
            flag_key: "new-ui",
            user_id: "usr_7",
            variant: "on",
            source: "member:mem_1",
            set_at: Date.parse("2026-11-20T10:00:00Z"),
            expires_at: null,
          },
        ],
        next: null,
      }),
      "flags.set_user_override": () => ({ flag_key: "new-ui", variant: "on" }),
      "flags.clear_user_override": () => ({ flag_key: "new-ui", variant: null }),
      "flags.clear_flag_overrides": () => ({ removed: 1 }),
    });
    const { findByRole, user } = renderRoute("/acme/app/staging/flags/new-ui/overrides", {
      api: a,
    });
    const table = await findByRole("table", { name: "Per-user overrides" });
    expect(await within(table).findByText("usr_7")).toBeTruthy();
    expect(within(table).getByText("never")).toBeTruthy();
    await user.click(within(table).getByRole("button", { name: /^More actions usr_7/ }));
    await user.click(await findByRole("menuitem", { name: "Remove override" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.clear_user_override")).toEqual([
        { env_id: "env_staging", key: "new-ui", user_id: "usr_7" },
      ]),
    );
    // the toast's Undo sets it again
    await user.click(await findByRole("button", { name: "Undo" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.set_user_override")[0]).toMatchObject({
        user_id: "usr_7",
        variant: "on",
      }),
    );
    await user.click(await findByRole("button", { name: "Add override" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByLabelText("App user id"), "u_42");
    await user.type(within(dialog).getByLabelText(/Expires after/), "7");
    await user.click(within(dialog).getByRole("button", { name: "Set override" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.set_user_override").at(-1)).toEqual({
        env_id: "env_staging",
        key: "new-ui",
        app_user_id: "u_42",
        variant: "on",
        ttl_ms: 7 * 86_400_000,
      }),
    );
    await user.click(await findByRole("button", { name: "Remove all" }));
    const confirm = await findByRole("alertdialog");
    await user.click(within(confirm).getByRole("button", { name: "Remove all" }));
    await waitFor(() =>
      expect(callsOf(a, "flags.clear_flag_overrides")).toEqual([
        { env_id: "env_staging", key: "new-ui" },
      ]),
    );
  });

  it("shows exposures, code references and the SDK snippet", async () => {
    const a = api({
      "flags.exposures": () => ({
        days: 30,
        series: [{ day: "2026-11-21", variant: "on", units: 12, exposures: 30 }],
      }),
      "flags.code_refs": () => ({
        refs: [
          {
            repo: "github.com/acme/app",
            branch: "main",
            path: "src/a.ts",
            line: 3,
            commit_sha: "abcdef1234567890",
            uploaded_at: "2026-11-20T10:00:00Z",
          },
        ],
        next: null,
      }),
    });
    const { findByRole, findByText, user } = renderRoute("/acme/app/staging/flags/new-ui/usage", {
      api: a,
    });
    expect(await findByText("src/a.ts:3")).toBeTruthy();
    expect(await findByText('ket.flags.isEnabled("new-ui")')).toBeTruthy();
    expect(await findByText("30 exposures over 1 days (on).")).toBeTruthy();
    await user.click(await findByRole("switch", { name: "View as table" }));
    const table = await findByRole("table", { name: "Exposures" });
    expect(within(table).getByText("12")).toBeTruthy();
    expect(callsOf(a, "flags.exposures")[0]).toEqual({
      env_id: "env_staging",
      key: "new-ui",
      days: 30,
    });
  });
});
