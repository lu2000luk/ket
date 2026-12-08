// Broadcast pages (22 §27, #421) against the mocked API with the screenshot fixtures: the audience builder's live
// estimate and per-part counts, the A/B setup reaching broadcasts.update, the upload mapping reaching
// audience_lists.create and .upload, and the pure helpers behind them.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { mappingInput, mappingIssue, mappingOf } from "@/components/marketing/list-upload";
import { withClickMap } from "@/components/marketing/message-preview";
import type { OpInput, OpName } from "@/lib/api";
import {
  addVariant,
  blockIssues,
  defaultBlock,
  evenWeights,
  type ListPreview,
  PARTS,
  removeVariant,
  setMode,
  stableJson,
} from "@/lib/broadcasts";
import type { Me } from "@/lib/session";
import { mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { BROADCAST_SHOTS } from "../../e2e/shots.broadcasts";
import { ME } from "../../e2e/shots.manifest";

type Handler = (input: OpInput) => unknown;

function api(extra: Partial<Record<OpName, Handler>> = {}) {
  const fixtures = BROADCAST_SHOTS[0].ops ?? {};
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

const P = "/acme/app/production/messaging";

describe("block helpers", () => {
  it("weights always add up to 100 000", () => {
    for (const n of [1, 2, 3, 7]) expect(evenWeights(n).reduce((s, w) => s + w, 0)).toBe(PARTS);
    expect(evenWeights(3)).toEqual([33_334, 33_333, 33_333]);
  });

  it("a second variant turns on a split; test-then-winner takes the default test group; one variant turns it off", () => {
    const two = addVariant(defaultBlock());
    expect(two.variants.map((v) => [v.key, v.weight])).toEqual([
      ["a", 50_000],
      ["b", 50_000],
    ]);
    expect(two.ab.mode).toBe("split");
    const ttw = setMode(two, "test_then_winner");
    expect(ttw.ab.test_fraction).toBe(20_000);
    expect(setMode(ttw, "split").ab.test_fraction).toBeUndefined();
    expect(removeVariant(ttw, "b").ab.mode).toBe("off");
  });

  it("lists what blocks sending like the server", () => {
    const keys = blockIssues(defaultBlock()).map((i) => i.key);
    expect(keys).toEqual(["bc.issue_audience", "bc.issue_content"]);
    const b = addVariant({
      ...defaultBlock(),
      audience: { include: [{ cohort: "coh_1" }], match: "any", exclude: [] },
      holdout: { fraction: 90_000 },
    });
    const bad = setMode(
      { ...b, variants: b.variants.map((v) => ({ ...v, weight: 10 })) },
      "test_then_winner",
    );
    expect(blockIssues(bad).map((i) => i.key)).toEqual(
      expect.arrayContaining(["bc.issue_weights", "bc.issue_fractions"]),
    );
  });

  it("compares blocks whatever the key order", () => {
    expect(stableJson({ b: 1, a: { d: [1, { y: 2, x: 1 }], c: 0 } })).toBe(
      stableJson({ a: { c: 0, d: [1, { x: 1, y: 2 }] }, b: 1 }),
    );
  });

  it("draws each link's click share once, matched by URL in order", () => {
    const html =
      '<p><a href="https://a.dev/x">X</a> <a href="https://a.dev/x">X again</a> <a href="/y">Y</a></p>';
    const out = withClickMap(
      html,
      [{ url: "https://a.dev/x", share: 0.75, unique_clicks: 30 }],
      "#000",
    );
    expect(out.match(/75%/g)).toHaveLength(1);
    expect(out).toContain('title="30 unique clicks"');
    expect(out).toContain('<a href="/y">Y</a>');
  });

  it("maps a preview to Op fields; profiles only for email and phone, with the attestation", () => {
    const p: ListPreview = {
      format: "csv",
      encoding: "utf-8",
      delimiter: ",",
      header: true,
      columns: ["Phone", "Name"],
      rows: [],
      suggested_id_column: "Phone",
      suggested_id_kind: "phone",
    };
    const m = {
      ...mappingOf(p),
      columns: ["Name", "Phone"],
      default_region: "it",
      unmatched_policy: "create_profiles" as const,
    };
    expect(mappingIssue(m)).toBeTruthy();
    expect(mappingIssue({ ...m, attested: true })).toBeNull();
    expect(mappingInput({ ...m, attested: true })).toEqual({
      id_column: "Phone",
      id_kind: "phone",
      columns: ["Name"],
      default_region: "IT",
      unmatched_policy: "create_profiles",
      consent_basis: "attested",
    });
    expect(mappingInput({ ...m, id_kind: "app_user_id" })).toMatchObject({
      unmatched_policy: "skip",
    });
    expect(mappingInput({ ...m, id_kind: "app_user_id" })).not.toHaveProperty("consent_basis");
  });
});

describe("composer", () => {
  it("estimates the audience as it is built and shows each part's count", async () => {
    const a = api();
    const { findByText, findByRole, user } = renderRoute(`${P}/broadcasts/december-newsletter`, {
      api: a,
    });
    expect(await findByText("11,240")).toBeTruthy();
    expect(await findByText("1,842")).toBeTruthy();
    expect(calls(a, "broadcasts.estimate")[0].broadcast).toMatchObject({
      audience: { include: [{ cohort: "coh_active" }, { list: "aul_webinar" }], match: "any" },
    });
    await user.click(await findByRole("button", { name: "Remove Include 2" }));
    await waitFor(
      () => {
        const last = calls(a, "broadcasts.estimate").at(-1)?.broadcast as {
          audience: { include: unknown[] };
        };
        expect(last.audience.include).toEqual([{ cohort: "coh_active" }]);
      },
      { timeout: 3000 },
    );
  });

  it("sets up a test-then-winner and saves it with the draft revision", async () => {
    const a = api({ "broadcasts.update": (i) => ({ ...(i as object), draft_rev: 5 }) });
    const { findByRole, findAllByRole, user } = renderRoute(`${P}/broadcasts/spring-sale`, {
      api: a,
    });
    await user.click((await findAllByRole("button", { name: "Add variant" }))[0]);
    await user.click(await findByRole("tab", { name: "Test, then winner" }));
    await user.click(await findByRole("button", { name: "Save" }));
    await waitFor(() => expect(calls(a, "broadcasts.update")).toHaveLength(1));
    const input = calls(a, "broadcasts.update")[0];
    expect(input.expected_rev).toBe(4);
    expect(input.broadcast).toMatchObject({
      ab: { mode: "test_then_winner", test_fraction: 20_000 },
      variants: [
        { key: "a", weight: 50_000 },
        { key: "b", weight: 50_000 },
      ],
    });
  });
});

describe("audience lists", () => {
  it("previews an uploaded file, maps its columns and imports it", async () => {
    const a = api({
      "audience_lists.create": (i) => ({ id: "aul_new", ...(i as object) }),
      "audience_lists.upload": () => ({ audience_list: { id: "aul_new" }, upload: null }),
    });
    const { findAllByRole, findByRole, user } = renderRoute(`${P}/lists`, { api: a });
    await user.click((await findAllByRole("button", { name: "New list" }))[0]);
    const dialog = within(await findByRole("dialog"));
    const input = (await findByRole("dialog")).querySelector(
      "input[type=file]",
    ) as HTMLInputElement;
    const csv = "Email;First name;Company\nada@example.com;Ada;Engines\n";
    await user.upload(input, new File([csv], "webinar.csv", { type: "text/csv" }));
    await waitFor(() => expect(calls(a, "audience_lists.preview")).toHaveLength(1));
    expect(calls(a, "audience_lists.preview")[0]).toMatchObject({ content: csv, encoding: "utf8" });
    // the suggested identifier column is preselected; one extra column becomes a template variable
    expect(await dialog.findByRole("table", { name: "First rows" })).toBeTruthy();
    await user.click(dialog.getByRole("checkbox", { name: "list.First name" }));
    await user.click(dialog.getByRole("button", { name: "Import" }));
    await waitFor(() => expect(calls(a, "audience_lists.upload")).toHaveLength(1));
    expect(calls(a, "audience_lists.create")[0]).toMatchObject({
      name: "webinar",
      source: "upload",
    });
    expect(calls(a, "audience_lists.upload")[0]).toMatchObject({
      id: "aul_new",
      filename: "webinar.csv",
      id_column: "Email",
      id_kind: "email",
      columns: ["First name"],
      unmatched_policy: "skip",
      content: csv,
      encoding: "utf8",
    });
  });
});
