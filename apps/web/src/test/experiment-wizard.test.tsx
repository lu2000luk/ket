// The new experiment wizard against a mocked API: a metric created in place is selected and the draft keeps its
// values; a rule that does not split gets "Create splitting rule", inline and on the server's error.
import { waitFor, within } from "@testing-library/react";
import { beforeEach, describe, expect, it } from "vitest";
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import type { EnvFlag, Rule } from "@/lib/flags";
import { me, mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const flag = (rules: Rule[]): EnvFlag =>
  ({
    id: "flg_1",
    project_id: "prj_app",
    key: "new-ui",
    name: "New UI",
    value_type: "boolean",
    variants: [
      { key: "off", value: false },
      { key: "on", value: true },
    ],
    archived_at: null,
    env_id: "env_staging",
    version: 3,
    enabled: true,
    off_variant: "off",
    default_serve: { variant: "off" },
    rules,
    targets: {},
    prerequisites: [],
    bucket_by: "user",
  }) as unknown as EnvFlag;

const split: Rule = {
  id: "r1",
  expr: "true",
  split: [
    ["off", 50_000],
    ["on", 50_000],
  ],
};
const fixed: Rule = { id: "r2", expr: 'user.plan == "pro"', serve: "on" };

function api(rules: Rule[], ops: Partial<Record<OpName, (i: OpInput) => unknown>> = {}) {
  const metrics: unknown[] = [];
  return mockApi({
    requests: signedIn(me()),
    ops: {
      "flags.get": () => flag(rules),
      "flags.list": () => ({ flags: [flag(rules)], next: null }),
      "layers.list": () => ({ layers: [], next: null }),
      "metrics.list": () => ({ metrics, next: null }),
      "metrics.create": (i) => {
        const m = { ...i, id: "met_new", description: null };
        metrics.push(m);
        return m;
      },
      "flags.validate_expression": () => ({ valid: true, errors: [], locality: "local" }),
      "flags.update": (i) => flag(i.rules as Rule[]),
      ...ops,
    },
  });
}

const WIZARD = "/acme/app/staging/experiments/new?flag=new-ui";

beforeEach(() => sessionStorage.clear());

describe("new experiment wizard", () => {
  it("selects a metric created in place and keeps the earlier steps", async () => {
    const a = api([split]);
    const { findByRole, findByLabelText, getByRole, user } = renderRoute(WIZARD, { api: a });
    await user.type(await findByLabelText("Name"), "Checkout");
    await user.click(getByRole("button", { name: "Next" }));
    await user.click(await findByRole("combobox", { name: "Rule" }));
    await user.click(await findByRole("option", { name: /Rule 1/ }));
    await user.click(getByRole("button", { name: "Next" }));

    await user.click(await findByRole("button", { name: "New metric" }));
    const sheet = await findByRole("dialog");
    await user.type(within(sheet).getByLabelText("Name"), "Purchase rate");
    await user.type(within(sheet).getByLabelText("Event"), "purchase");
    await user.click(within(sheet).getByRole("button", { name: "Create metric" }));

    await waitFor(() =>
      expect(getByRole("combobox", { name: "Primary metric" }).textContent).toContain(
        "Purchase rate",
      ),
    );
    expect(a.calls.some((c) => c.name === "metrics.create")).toBe(true);
    // still on the wizard, with the basics as typed
    await user.click(getByRole("button", { name: /Basics/ }));
    expect(((await findByLabelText("Name")) as HTMLInputElement).value).toBe("Checkout");
    expect(
      JSON.parse(sessionStorage.getItem("ket:experiment-draft:env_staging") ?? "{}"),
    ).toMatchObject({
      draft: { name: "Checkout", rule_id: "r1", primary_metric: "met_new" },
    });
  });

  it("turns a rule that does not split into a split in place", async () => {
    const a = api([split, fixed]);
    const { findByRole, findByLabelText, getByRole, user } = renderRoute(WIZARD, { api: a });
    await user.type(await findByLabelText("Name"), "Pro");
    await user.click(getByRole("button", { name: "Next" }));
    await user.click(await findByRole("combobox", { name: "Rule" }));
    await user.click(await findByRole("option", { name: /Rule 2/ }));
    expect((await findByRole("alert")).textContent).toContain(
      "Rule 2 must split traffic between at least two variants.",
    );

    await user.click(getByRole("button", { name: "Create splitting rule" }));
    const dialog = await findByRole("dialog");
    within(dialog).getByText("Split Rule 2 itself");
    expect(within(dialog).getAllByRole("radio")[0].getAttribute("aria-checked")).toBe("true");
    const save = within(dialog).getByRole("button", { name: "Save" }) as HTMLButtonElement;
    // the condition is checked first (Save waits for it)
    await waitFor(() =>
      expect(a.calls.some((c) => c.name === "flags.validate_expression")).toBe(true),
    );
    await waitFor(() => expect(save.disabled).toBe(false));
    await user.click(save);

    await waitFor(() => expect(a.calls.some((c) => c.name === "flags.update")).toBe(true));
    const input = a.calls.find((c) => c.name === "flags.update")?.input as { rules: Rule[] };
    expect(input.rules[1]).toMatchObject({
      id: "r2",
      split: [
        ["off", 50_000],
        ["on", 50_000],
      ],
    });
    expect(input.rules[1].serve).toBeUndefined();
  });

  it("offers the fix on the server's error and checks again after it", async () => {
    sessionStorage.setItem(
      "ket:experiment-draft:env_staging",
      JSON.stringify({
        step: "review",
        draft: { name: "Pro", key: "pro", flag: "new-ui", rule_id: "r1", primary_metric: "met_1" },
      }),
    );
    const a = api([split], {
      "metrics.list": () => ({ metrics: [], next: null }),
      "experiments.create": () => {
        throw new ApiError(
          422,
          "invalid_input",
          "Rule 1 must split traffic between at least two variants",
          {
            reason: "rule_not_split",
            rule_id: "r1",
            rule_number: 1,
          },
        );
      },
    });
    const { findByRole, queryByRole, getByRole, user } = renderRoute(WIZARD, { api: a });
    await user.click(await findByRole("button", { name: "Create draft" }));
    expect((await findByRole("alert")).textContent).toContain("Rule 1 must split traffic");

    await user.click(getByRole("button", { name: "Create splitting rule" }));
    const dialog = await findByRole("dialog");
    const save = within(dialog).getByRole("button", { name: "Save" }) as HTMLButtonElement;
    // the condition is checked first (Save waits for it)
    await waitFor(() =>
      expect(a.calls.some((c) => c.name === "flags.validate_expression")).toBe(true),
    );
    await waitFor(() => expect(save.disabled).toBe(false));
    await user.click(save);
    await waitFor(() => expect(a.calls.some((c) => c.name === "flags.update")).toBe(true));
    await waitFor(() => expect(queryByRole("dialog")).toBeNull());
    expect(queryByRole("alert")).toBeNull();
  });
});
