// The survey Source tab (14 §12) against the mocked API: the mapping checks the server runs, linking a form with an
// edited mapping, a blocked save on a wrong scale, and the per-user link builder.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import type { OpInput } from "@/lib/api";
import type { Survey } from "@/lib/feedback";
import {
  entryError,
  type MappingEntry,
  mappingInput,
  mappingProblems,
  slug,
  typesFor,
} from "@/lib/forms";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const PERMS = ["surveys:read", "surveys:write", "integrations:read", "feedback:read"];
const member = () =>
  me({ orgs: [org("acme", [project("app", [env("production", "production")], PERMS)])] });

const nps: MappingEntry = {
  ref: "q1",
  title: "Recommend us?",
  kind: "opinion_scale",
  type: "nps",
  id: "nps",
  low: 0,
  high: 10,
};
const five: MappingEntry = {
  ref: "q2",
  title: "Happy?",
  kind: "rating",
  type: "rating",
  id: "happy",
  low: 1,
  high: 5,
};
const plan: MappingEntry = {
  ref: "q3",
  title: "Plan",
  kind: "multiple_choice",
  type: "single_choice",
  id: "plan",
  choices: [
    { label: "Free", value: "free" },
    { label: "Pro", value: "pro" },
  ],
};
const who: MappingEntry = {
  ref: "h1",
  title: "ket_respondent",
  kind: "hidden",
  type: "respondent",
};

describe("mapping checks", () => {
  it("checks each entry like the server", () => {
    expect(entryError(nps)).toBeNull();
    expect(entryError({ ...nps, high: 5 })).toBe("NPS needs a 0-10 scale");
    expect(entryError({ ...five, type: "csat" })).toBeNull();
    expect(entryError({ ...five, type: "ces" })).toBe("Effort needs a 7-point scale");
    expect(entryError({ ...five, id: "Happy" })).toMatch(/starts with a letter/);
    expect(entryError({ ...plan, choices: plan.choices?.slice(0, 1) })).toMatch(/2 to 20 choices/);
    expect(
      entryError({
        ...plan,
        choices: [
          { label: "A", value: "A!" },
          { label: "B", value: "b" },
        ],
      }),
    ).toBe("invalid choice value");
    expect(entryError(who)).toBeNull();
    expect(entryError({ ...who, type: "matrix" })).toMatch(/unknown type/);
  });

  it("checks the whole mapping: ids, respondent, count", () => {
    expect(mappingProblems([nps, five, plan, who])).toEqual({ entries: {}, mapping: null });
    expect(mappingProblems([{ ...nps, type: "skip" }]).mapping).toBe(
      "map at least one question of the form",
    );
    expect(mappingProblems([nps, { ...five, id: "nps" }]).entries).toEqual({
      q2: "the id nps is taken",
    });
    expect(mappingProblems([nps, who, { ...who, ref: "h2" }]).mapping).toBe(
      "at most one question holds the respondent",
    );
    const many = Array.from({ length: 21 }, (_, i) => ({ ...nps, ref: `r${i}`, id: `q${i}` }));
    expect(mappingProblems(many).mapping).toBe("at most 20 questions can be mapped");
  });

  it("offers only the types a question fits and sends the editable fields", () => {
    expect(typesFor(five)).toEqual(["csat", "rating", "open_text", "respondent", "skip"]);
    expect(typesFor(nps)).toContain("nps");
    expect(slug("How happy are you?", new Set(["how_happy_are_you"]))).toBe("how_happy_are_you_2");
    expect(slug("123", new Set())).toBe("q");
    expect(mappingInput([five, { ...plan, type: "skip" }])).toEqual([
      { ref: "q2", type: "rating", id: "happy", title: "Happy?" },
      { ref: "q3", type: "skip", title: "Plan" },
    ]);
  });
});

const survey: Survey = {
  id: "srv_1",
  project_id: "prj_app",
  key: "nps-q4",
  name: "NPS Q4",
  description: null,
  type: "nps",
  questions: [],
  archived: false,
  states: [],
  inserted_at: "2026-11-21T10:00:00.000000Z",
  updated_at: "2026-11-21T10:00:00.000000Z",
};

const external = {
  integration: "int_tf",
  kind: "typeform",
  form_id: "aBcD1234",
  title: "Product NPS",
  url: "https://acme.typeform.com/to/aBcD1234",
  mapping: [nps, five, who],
  respondent: { param: "ket_respondent", kind: "app_user_id" as const, signed: true },
  pending: ["q9"],
  changed: [],
  push: { status: "registered", at: "2026-12-01T10:00:00Z" },
  last_response_at: "2026-12-08T09:00:00Z",
};

function api(s: Survey, ops: Record<string, (i: OpInput) => unknown> = {}) {
  return mockApi({
    requests: signedIn(member()),
    ops: {
      "surveys.get": () => s,
      "feedback_settings.get": () => ({ effective: {}, stored: {} }),
      "integrations.list": () => ({
        integrations: [{ id: "int_tf", kind: "typeform", name: "typeform", scope: "project" }],
        next: null,
      }),
      "forms.list": () => ({ forms: [{ id: "aBcD1234", title: "Product NPS" }] }),
      "forms.preview_mapping": () => ({
        form: { id: "aBcD1234", title: "Product NPS", hidden: ["ket_respondent"] },
        mapping: [nps, five, who],
        respondent: { param: "ket_respondent", kind: "app_user_id", signed: true },
      }),
      "surveys.link_form": () => ({ ...s, external }),
      "surveys.update_mapping": () => ({ ...s }),
      "surveys.import_runs": () => ({
        runs: [
          {
            id: "isr_1",
            integration_id: "int_tf",
            kind: "sync",
            status: "ok",
            stats: { imported: 3, duplicates: 1, failed: 0 },
            started_at: "2026-12-08T09:00:00Z",
            finished_at: "2026-12-08T09:00:02Z",
          },
        ],
        next: null,
      }),
      "surveys.link": () => ({
        url: "https://acme.typeform.com/to/aBcD1234#ket_respondent=ket_rt_x",
      }),
      ...ops,
    },
  });
}

const BASE = "/acme/app/production/surveys/srv_1?tab=source";
const last = (a: ReturnType<typeof api>, name: string) =>
  a.calls.filter((c) => c.name === name).at(-1)?.input as Record<string, unknown> | undefined;

describe("survey source tab", () => {
  it("links a form with an edited mapping", async () => {
    const a = api(survey);
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await user.click(await findByRole("combobox", { name: "Form" }));
    await user.click(await findByRole("option", { name: "Product NPS" }));
    const table = await findByRole("table", { name: "Mapping" });
    await user.click(within(table).getByRole("combobox", { name: "Import Happy? as" }));
    await user.click(await findByRole("option", { name: "CSAT (1-5)" }));
    await user.click(await findByRole("button", { name: "Link form" }));
    await waitFor(() => expect(last(a, "surveys.link_form")).toBeTruthy());
    const input = last(a, "surveys.link_form") as { mapping: { ref: string; type: string }[] };
    expect(input).toMatchObject({ integration: "int_tf", form_id: "aBcD1234", backfill: true });
    expect(input.mapping.find((e) => e.ref === "q2")?.type).toBe("csat");
  });

  it("blocks saving an invalid mapping and shows the problem on the row", async () => {
    const a = api({ ...survey, external });
    const { findByRole, findByText, user } = renderRoute(BASE, { api: a });
    expect(await findByText("The form changed")).toBeTruthy();
    const table = await findByRole("table", { name: "Mapping" });
    const id = within(table).getByRole("textbox", { name: "Ket id of Happy?" });
    await user.clear(id);
    await user.type(id, "nps");
    expect(await within(table).findByText("the id nps is taken")).toBeTruthy();
    expect((await findByRole("button", { name: "Save mapping" })).hasAttribute("disabled")).toBe(
      true,
    );
    await user.clear(id);
    await user.type(id, "happy");
    await user.click(await findByRole("button", { name: "Save mapping" }));
    await waitFor(() => expect(last(a, "surveys.update_mapping")).toBeTruthy());
  });

  it("unlinks from the page menu", async () => {
    const a = api({ ...survey, external }, { "surveys.unlink_form": () => survey });
    const { findByRole, user } = renderRoute(BASE, { api: a });
    await user.click(await findByRole("button", { name: "More actions" }));
    await user.click(await findByRole("menuitem", { name: "Unlink form" }));
    const dialog = await findByRole("alertdialog");
    await user.click(within(dialog).getByRole("button", { name: "Unlink form" }));
    await waitFor(() => expect(last(a, "surveys.unlink_form")).toMatchObject({ id: "srv_1" }));
  });

  it("builds a per-user link", async () => {
    const a = api({ ...survey, external });
    const { findByRole, findByText, user } = renderRoute(BASE, { api: a });
    expect(await findByText("Imported 3 · Duplicates 1")).toBeTruthy();
    await user.type(await findByRole("textbox", { name: "User id" }), "u_123");
    await user.type(await findByRole("textbox", { name: "Extra parameters" }), "plan=pro");
    await user.click(await findByRole("button", { name: "Build link" }));
    expect(await findByText(/ket_rt_x/)).toBeTruthy();
    expect(last(a, "surveys.link")).toMatchObject({
      app_user_id: "u_123",
      params: { plan: "pro" },
    });
  });

  it("asks to connect a platform when there is none", async () => {
    const a = api(survey, { "integrations.list": () => ({ integrations: [], next: null }) });
    const { findByText, findByRole } = renderRoute(BASE, { api: a });
    expect(await findByText("Connect a form platform to import its responses here")).toBeTruthy();
    expect(await findByRole("link", { name: "Connect a form platform" })).toBeTruthy();
  });
});
