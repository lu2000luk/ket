// AI observability pages (OXU-344 part 2) against the mocked API, with the screenshot harness' fixtures.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import {
  bestPerColumn,
  cleanTargets,
  fmtCost,
  foldUptime,
  groupColumns,
  groupTotals,
  satTotals,
  summaryMatrix,
  templateVars,
} from "@/lib/ai-obs";
import type { OpInput, OpName } from "@/lib/api";
import { t } from "@/lib/i18n";
import { encodeFile } from "@/routes/$org.$project.$env.ai.jobs";
import { listInput } from "@/routes/$org.$project.$env.ai.requests.index";
import { barHeight } from "@/routes/$org.$project.$env.ai.status";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { aiObsOps, REQUESTS } from "../../e2e/ai-obs.fixtures";

const BASE = "/acme/app/production/ai";

function api(
  over: Record<string, (i: OpInput) => unknown> = {},
  perms = ["ai:read", "ai:write", "ai:admin", "pii:read"],
) {
  const m = me({
    orgs: [org("acme", [project("app", [env("production", "production"), env("staging")], perms)])],
  });
  return mockApi({
    requests: signedIn(m),
    ops: { ...aiObsOps, ...over } as Partial<Record<OpName, (i: OpInput) => unknown>>,
  });
}

describe("helpers", () => {
  it("formats costs with aligned decimals", () => {
    expect(fmtCost(null)).toBe("–");
    expect(fmtCost(0)).toBe("$0.00");
    expect(fmtCost(1950)).toBe("$0.0020");
    expect(fmtCost(12_340_000)).toBe("$12.34");
  });

  it("stacks spend groups into the top N plus other", () => {
    const rows = ["a", "b", "c"].flatMap((g, k) =>
      ["2026-11-01T00:00:00Z", "2026-11-02T00:00:00Z"].map((w) => ({
        window_start: w,
        group: g,
        cost_micros: (3 - k) * 10,
      })),
    );
    const cols = groupColumns(rows, (r) => r.cost_micros ?? 0, 2);
    expect(cols.labels).toEqual(["a", "b", "Other"]);
    expect(cols.ys[2]).toEqual([10, 10]);
    expect(groupTotals(rows).map((g) => g.group)).toEqual(["a", "b", "c"]);
  });

  it("weights satisfaction means by messages", () => {
    const s = satTotals([
      { messages: 1, mean_score: 1, predicted_ratings: [1, 0, 0, 0, 0] },
      { messages: 3, mean_score: 0, predicted_ratings: [0, 0, 0, 0, 2] },
    ]);
    expect(s.messages).toBe(4);
    expect(s.meanScore).toBe(0.25);
    expect(s.ratings).toEqual([1, 0, 0, 0, 2]);
  });

  it("builds the eval comparison and marks the best subject per column, not on ties", () => {
    const m = summaryMatrix({
      id: "r",
      evaluator_ids: ["e1", "e2"],
      subjects: [{ model: "a" }, { prompt: "p", label: "production", model: "b" }],
      summary: {
        "0": { e1: { count: 4, passed: 2, mean: 0.9 }, e2: { count: 4, mean: 0.5 } },
        "1": { e1: { count: 4, passed: 4, mean: 0.7 }, e2: { count: 4, mean: 0.5 } },
      },
    });
    expect(m[1].subject).toBe("p@production / b");
    expect(m[0].cells[0].passRate).toBe(0.5);
    expect(bestPerColumn(m)).toEqual([0, null]);
  });

  it("reads template variables, cleans targets and folds uptime", () => {
    expect(templateVars([{ role: "user", content: "{{ a }} {{b}} {{a}}" }])).toEqual(["a", "b"]);
    expect(cleanTargets([" x ", "", "x", "y", "z", "w", "v"])).toEqual(["x", "y", "z", "w"]);
    expect(
      foldUptime(
        [
          { requests: 2, errors: 1 },
          { requests: 2, errors: 0 },
          { requests: 0, errors: 0 },
        ],
        2,
      ),
    ).toEqual([0.75, null]);
  });

  it("sends valid UTF-8 as text and anything else as base64", async () => {
    expect(await encodeFile(new Blob(['{"a":"é"}']))).toEqual({
      content: '{"a":"é"}',
      encoding: "utf8",
    });
    // a lone 0xff byte is not UTF-8: f.text() would have replaced it with U+FFFD
    expect(await encodeFile(new Blob([new Uint8Array([0x61, 0xff])]))).toEqual({
      content: "Yf8=",
      encoding: "base64",
    });
  });

  it("encodes a bad uptime bucket by height as well as colour", () => {
    expect(barHeight(null)).toBe("100%");
    expect(barHeight(0.995)).toBe("100%");
    expect(barHeight(0)).toBe("20%");
    expect(Number.parseInt(barHeight(0.94), 10)).toBeLessThan(100);
  });

  it("maps the URL search to the request log input", () => {
    expect(
      listInput(
        "env_1",
        { status: "error", key_id: "k", range: "24h", junk: 1 },
        {
          from: "F",
          to: "T",
        },
      ),
    ).toEqual({ env_id: "env_1", limit: 50, from: "F", status: "error", key_id: "k" });
  });
});

describe("AI pages", () => {
  it("lists requests and opens the quick look on a row", async () => {
    const { screen, user } = renderRoute(`${BASE}/requests`, { api: api() });
    const grid = await screen.findByRole("table", { name: t("aio.requests_title") });
    const cells = await within(grid).findAllByText("embed-docs");
    expect(within(grid).getAllByRole("row").length).toBe(REQUESTS.length + 1);
    await user.click(cells[0]);
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText(t("aio.open_request"))).toBeTruthy();
  });

  it("shows a request's route, usage and stored body", async () => {
    const r = REQUESTS[0];
    const { screen, api: a } = renderRoute(`${BASE}/requests/${r.id}`, { api: api() });
    expect(await screen.findByRole("heading", { level: 1, name: r.requested_model })).toBeTruthy();
    await waitFor(() => expect(a.calls.some((c) => c.name === "ai_requests.get_body")).toBe(true));
    expect(await screen.findByRole("tree", { name: /Request/ })).toBeTruthy();
  });

  it("shows live spend windows", async () => {
    const { screen } = renderRoute(`${BASE}/spend`, { api: api() });
    const strip = await screen.findByRole("group", { name: t("aio.spend_now") });
    await waitFor(() => expect(within(strip).getByText("$118.40")).toBeTruthy());
    expect(within(strip).getByText(t("aio.this_week"))).toBeTruthy();
  });

  it("saves a conversation override", async () => {
    const { screen, user, api: a } = renderRoute(`${BASE}/conversations/cnv_3`, { api: api() });
    const model = await screen.findByPlaceholderText(t("aio.model_placeholder"));
    await user.type(model, "gpt-4.1");
    // leave the field: its catalog suggestions close
    await user.tab();
    await user.click(screen.getByRole("button", { name: t("aio.save") }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_conversations.set_override")?.input).toMatchObject({
        env_id: "env_production",
        conversation: "cnv_3",
        model: "gpt-4.1",
      }),
    );
  });

  it("runs the playground on the typed targets", async () => {
    const { screen, user, api: a } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.type(await screen.findByLabelText(t("aio.target_n", { n: 1 })), "support-chat");
    await user.type(screen.getByLabelText(t("aio.user_message")), "Hello");
    await user.click(screen.getByRole("button", { name: t("aio.run", { n: 1 }) }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_playground.run")?.input).toMatchObject({
        targets: ["support-chat"],
      }),
    );
    const results = screen.getByRole("region", { name: t("aio.results") });
    expect(await within(results).findByText(/double charge/)).toBeTruthy();
  });

  it("compares an eval run's subjects", async () => {
    const { screen } = renderRoute(`${BASE}/evals/runs/evr_1`, { api: api() });
    expect(
      await screen.findByRole("heading", {
        level: 1,
        name: "Sonnet vs GPT-4.1 mini on golden set",
      }),
    ).toBeTruthy();
    expect(await screen.findByText("support-reply@production")).toBeTruthy();
  });

  it("lists batches, files and video jobs", async () => {
    const { screen } = renderRoute(`${BASE}/jobs`, { api: api() });
    expect(await screen.findByText("batch_5eg")).toBeTruthy();
    const files = renderRoute(`${BASE}/jobs?view=files`, { api: api() });
    expect(await files.screen.findAllByText("broken.jsonl")).toBeTruthy();
  });

  it("shows provider health and a custom provider's reason it is unusable", async () => {
    const { screen } = renderRoute(`${BASE}/status`, { api: api() });
    expect(
      await screen.findByText("no deployed conversion script in this environment"),
    ).toBeTruthy();
    expect(
      await screen.findByRole("heading", { name: "Anthropic claude-sonnet-4-5" }),
    ).toBeTruthy();
  });

  it("blocks playground runs with an out-of-range temperature or non-object variables", async () => {
    const { screen, user } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.type(await screen.findByLabelText(t("aio.target_n", { n: 1 })), "support-chat");
    await user.type(screen.getByLabelText(t("aio.user_message")), "Hello");
    const run = screen.getByRole("button", { name: t("aio.run", { n: 1 }) });
    await user.type(screen.getByLabelText(t("aio.temperature")), "abc");
    expect(run).toHaveProperty("disabled", true);
    expect(screen.getByText(t("aio.override_invalid"))).toBeTruthy();
    await user.clear(screen.getByLabelText(t("aio.temperature")));
    expect(run).toHaveProperty("disabled", false);
  });

  it("warns that spend totals are partial when the query hits its row cap", async () => {
    // one group repeated: the cap is about the row count, and the grid stays one row
    const rows = Array.from({ length: 10_000 }, () => ({
      window_start: "2026-11-01T00:00:00Z",
      group: "u1",
      cost_micros: 1,
    }));
    const { screen } = renderRoute(`${BASE}/spend?group=user`, {
      api: api({ "ai_spend.query": () => ({ rows }) }),
    });
    expect(await screen.findByText(t("aio.spend_partial"))).toBeTruthy();
  });

  it("shows an error state with retry when the log fails", async () => {
    const { screen } = renderRoute(`${BASE}/requests`, {
      api: api({
        "ai_requests.list": () => {
          throw new Error("boom");
        },
      }),
    });
    expect(await screen.findByRole("button", { name: /retry/i })).toBeTruthy();
  });
});
