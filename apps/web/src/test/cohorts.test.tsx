import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { renderRoute } from "@/test/render";
import { dataApi, inputs, WRITE } from "./data-fixtures";

const base = "/acme/app/production";

const pro = {
  id: "coh_pro",
  name: "Pro users",
  description: "Paying",
  kind: "dynamic" as const,
  definition: { match: "all", rules: [{ scope: "user", prop: "plan", op: "eq", value: "pro" }] },
  materializations: [
    { env_id: "env_production", size: 2, version: 3, materialized_at: "2026-03-04T10:00:00.000Z" },
  ],
  updated_at: "2026-03-04T10:00:00.000Z",
};

describe("/cohorts", () => {
  it("lists cohorts and imports a CSV as a static cohort", async () => {
    let imported: Record<string, unknown> | undefined;
    const api = dataApi(
      {
        "cohorts.list": () => ({ cohorts: [pro], next: null }),
        "cohorts.import_csv": (i) => {
          imported = i;
          return {
            cohort: { id: "coh_csv", name: i.name, kind: "static", definition: {} },
            accepted: 2,
            duplicates: 1,
            rejected: [{ line: 4, reason: "empty id" }],
            rejected_count: 1,
          };
        },
      },
      WRITE,
    );
    const { findByRole, findByText, user } = renderRoute(`${base}/cohorts`, { api });
    const table = await findByRole("table", { name: "Cohorts" });
    expect(
      (await within(table).findByRole("link", { name: "Pro users" })).getAttribute("href"),
    ).toBe(`${base}/cohorts/coh_pro`);

    await user.click(await findByRole("button", { name: "Import CSV" }));
    const dialog = await findByRole("dialog");
    await user.type(within(dialog).getByRole("textbox", { name: "Name" }), "Beta testers");
    await user.type(
      within(dialog).getByRole("textbox", { name: "CSV text" }),
      "id{enter}42{enter}43",
    );
    await user.click(within(dialog).getByRole("button", { name: "Import" }));
    expect(await findByText("2 accepted, 1 duplicates, 1 rejected.")).toBeTruthy();
    expect(await findByText("Line 4: empty id")).toBeTruthy();
    expect(imported).toEqual({
      project_id: "prj_app",
      csv: "id\n42\n43",
      id_type: "app_user_id",
      delimiter: ",",
      name: "Beta testers",
    });
  });
});

describe("/cohorts/$cohortId", () => {
  const ops = {
    "cohorts.get": () => pro,
    "cohorts.list": () => ({ cohorts: [pro], next: null }),
    "cohorts.size_history": () => ({
      points: [
        { materialized_at: "2026-03-04T10:00:00.000Z", size: 2, version: 3 },
        { materialized_at: "2026-03-03T10:00:00.000Z", size: 1, version: 2 },
      ],
    }),
    "cohorts.members": () => ({ members: ["usr_ada", "usr_bob"], next: null }),
  };

  it("shows size, history and members", async () => {
    const api = dataApi(ops);
    const { findByRole, findByText } = renderRoute(`${base}/cohorts/coh_pro`, { api });
    expect(await findByRole("heading", { name: "Pro users" })).toBeTruthy();
    expect(await findByText(/2 members, refreshed/)).toBeTruthy();
    const history = await findByRole("table", { name: "Size over time" });
    expect(within(history).getAllByRole("row")).toHaveLength(3);
    const members = await findByRole("list", { name: "Members" });
    expect(within(members).getByRole("link", { name: "usr_bob" }).getAttribute("href")).toBe(
      `${base}/users/usr_bob`,
    );
  });

  it("edits rules, refreshes and exports every page as one CSV", async () => {
    let updated: Record<string, unknown> | undefined;
    const pages: Record<string, unknown>[] = [];
    const api = dataApi(
      {
        ...ops,
        "cohorts.update": (i) => {
          updated = i;
          return { ...pro, ...i };
        },
        "cohorts.materialize": () => ({ env_id: "env_production", id: "coh_pro", queued: true }),
        "cohorts.export": (i) => {
          pages.push(i);
          return i.after
            ? // pages end every row with CRLF, as Ket.Cohorts.to_csv does
              { csv: "user_id,email\r\nusr_bob,b@x\r\n", next: null }
            : { csv: "user_id,email\r\nusr_ada,a@x\r\n", next: "p2" };
        },
      },
      WRITE,
    );
    const created: string[] = [];
    URL.createObjectURL = (b: Blob) => {
      void b.text().then((t) => created.push(t));
      return "blob:x";
    };
    URL.revokeObjectURL = () => undefined;
    const { findByRole, user } = renderRoute(`${base}/cohorts/coh_pro`, { api });
    const value = await findByRole("textbox", { name: "Value of rule 1" });
    await user.clear(value);
    await user.type(value, "team");
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() =>
      expect(updated).toEqual({
        project_id: "prj_app",
        id: "coh_pro",
        name: "Pro users",
        description: "Paying",
        definition: {
          match: "all",
          rules: [{ scope: "user", prop: "plan", op: "eq", value: "team" }],
        },
      }),
    );

    await user.click(await findByRole("button", { name: "Refresh now" }));
    await waitFor(() =>
      expect(inputs(api, "cohorts.materialize")).toEqual([
        { env_id: "env_production", id: "coh_pro" },
      ]),
    );

    await user.click(await findByRole("button", { name: "Export CSV" }));
    await waitFor(() =>
      expect(created).toEqual(["user_id,email\r\nusr_ada,a@x\r\nusr_bob,b@x\r\n"]),
    );
    expect(pages[0]).toMatchObject({ format: "csv", properties: ["email", "name"] });
    expect(pages[1]).toMatchObject({ after: "p2" });
  });
});

describe("/groups", () => {
  it("lists a type's groups and opens one", async () => {
    const api = dataApi({
      "groups.list_types": () => ({
        group_types: [{ name: "company", index: 0, display_name_plural: "Companies" }],
      }),
      "groups.list": () => ({
        groups: [
          {
            group_type: "company",
            group_key: "acme",
            first_seen: "2026-03-01T10:00:00.000Z",
            last_seen: "2026-03-04T10:00:00.000Z",
            event_count: 40,
            users: 3,
            properties: { plan: "pro" },
          },
        ],
        next: null,
      }),
      "groups.property_definitions": () => [{ key: "plan", type: "string", groups: 1 }],
      "groups.get": () => ({
        group_type: "company",
        group_key: "acme",
        group_type_index: 0,
        properties: { plan: "pro" },
      }),
      "groups.users": () => ({
        users: [{ user_id: "usr_ada", last_seen: "2026-03-04T10:00:00.000Z", event_count: 4 }],
        next: null,
      }),
      "events.list": () => ({ events: [], next: null }),
    });
    const { findByRole, user } = renderRoute(`${base}/groups`, { api });
    const table = await findByRole("table", { name: "Companies" });
    expect(await within(table).findByText("plan=pro")).toBeTruthy();
    await user.click(within(table).getByRole("link", { name: "acme" }));
    const users = await findByRole("table", { name: "Users" });
    expect(within(users).getByRole("link", { name: "usr_ada" })).toBeTruthy();
    await waitFor(() =>
      expect(inputs(api, "events.list")[0]).toMatchObject({
        filters: [{ scope: "group", prop: "0", op: "eq", value: "acme" }],
      }),
    );
  });
});
