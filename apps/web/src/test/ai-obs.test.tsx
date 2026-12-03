// AI observability pages (OXU-344 part 2) against the mocked API, with the screenshot harness' fixtures.
import { waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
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
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import { t } from "@/lib/i18n";
import { encodeFile } from "@/routes/$org.$project.$env.ai.jobs";
import { idTime, retryFresh } from "@/routes/$org.$project.$env.ai.requests.$requestId";
import { listInput } from "@/routes/$org.$project.$env.ai.requests.index";
import { barHeight } from "@/routes/$org.$project.$env.ai.status";
import { env, ev, me, mockApi, org, project, type StreamHandler, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { aiObsOps, derivedConversation, REQUESTS } from "../../e2e/ai-obs.fixtures";

const BASE = "/acme/app/production/ai";

function api(
  over: Record<string, (i: OpInput) => unknown> = {},
  perms = ["ai:read", "ai:write", "ai:admin", "pii:read"],
  streams: Record<string, StreamHandler> = {},
) {
  const m = me({
    orgs: [org("acme", [project("app", [env("production", "production"), env("staging")], perms)])],
  });
  return mockApi({
    requests: signedIn(m),
    ops: { ...aiObsOps, ...over } as Partial<Record<OpName, (i: OpInput) => unknown>>,
    streams,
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

  it("waits for a fresh request's row instead of failing (the playground's open-in-log link)", async () => {
    let n = Date.now();
    let ts = "";
    for (let k = 0; k < 10; k++, n = Math.floor(n / 32))
      ts = "0123456789abcdefghjkmnpqrstvwxyz"[n % 32] + ts;
    const id = `air_${ts}${"0".repeat(16)}`;
    expect(Math.abs(idTime(id) - Date.now())).toBeLessThan(1000);
    let gets = 0;
    const { screen } = renderRoute(`${BASE}/requests/${id}`, {
      api: api({
        "ai_requests.get": () => {
          gets += 1;
          if (gets === 1) throw new ApiError(404, "not_found", "AI request not found");
          return { ...REQUESTS[0], id };
        },
      }),
    });
    expect(
      await screen.findByRole(
        "heading",
        { level: 1, name: REQUESTS[0].requested_model },
        { timeout: 3000 },
      ),
    ).toBeTruthy();
    expect(gets).toBe(2);
    // an old id that is not in the log fails at once
    expect(retryFresh(REQUESTS[0].id)(0, new ApiError(404, "not_found", "x"))).toBe(false);
  });

  it("shows live spend windows", async () => {
    const { screen } = renderRoute(`${BASE}/spend/explore`, { api: api() });
    const strip = await screen.findByRole("group", { name: t("aio.spend_now") });
    await waitFor(() => expect(within(strip).getByText("$118.40")).toBeTruthy());
    expect(within(strip).getByText(t("aio.this_week"))).toBeTruthy();
  });

  it("lists conversations with how they were identified and where they are pinned (owner item 3i)", async () => {
    const { screen, user, api: a } = renderRoute(`${BASE}/conversations`, { api: api() });
    const grid = await screen.findByRole("table", { name: t("aio.conversations_title") });
    expect((await within(grid).findAllByText(t("aio.ident_history"))).length).toBeGreaterThan(0);
    expect(within(grid).getAllByText("claude-sonnet-4-5").length).toBeGreaterThan(0);
    // the storage note only shows for conversations rebuilt from the request log
    expect(screen.queryByText(t("aio.storage_off"), { exact: false })).toBeNull();

    await user.type(screen.getByLabelText(t("aio.search_conversation")), "cnv_2");
    await waitFor(() =>
      expect(a.calls.filter((c) => c.name === "ai_conversations.list").at(-1)?.input).toMatchObject(
        {
          env_id: "env_production",
          q: "cnv_2",
        },
      ),
    );

    // a usr_ id filters by that user
    const box = screen.getByLabelText(t("aio.search_conversation"));
    await user.clear(box);
    await user.type(box, "usr_9");
    await waitFor(() =>
      expect(a.calls.filter((c) => c.name === "ai_conversations.list").at(-1)?.input).toMatchObject(
        { user_id: "usr_9" },
      ),
    );
  });

  it("says when conversations are rebuilt from the request log, and filters by provider", async () => {
    const { screen, api: a } = renderRoute(`${BASE}/conversations?provider_id=prv_ant`, {
      api: api({
        "ai_conversations.list": () => ({
          conversations: [1, 3].map(derivedConversation),
          next: null,
          source: "requests",
        }),
      }),
    });
    const note = (await screen.findByText(t("aio.storage_off"), { exact: false })).closest("p");
    expect(
      within(note as HTMLElement)
        .getByRole("link", { name: t("aio.storage_settings") })
        .getAttribute("href"),
    ).toBe(`${BASE}/settings`);
    expect(a.calls.find((c) => c.name === "ai_conversations.list")?.input).toMatchObject({
      provider_id: "prv_ant",
    });
  });

  it("shows an unstored conversation without the override editor", async () => {
    const { screen } = renderRoute(`${BASE}/conversations/cnv_3`, {
      api: api({ "ai_conversations.get": () => derivedConversation(3) }),
    });
    expect(await screen.findByText(t("aio.not_stored"))).toBeTruthy();
    expect(screen.getByText(t("aio.identified_by"))).toBeTruthy();
    expect(screen.queryByPlaceholderText(t("aio.model_placeholder"))).toBeNull();
  });

  it("adds prompt-cache hits and savings to the provider breakdown", async () => {
    const { screen, api: a } = renderRoute(`${BASE}/spend/explore?group=provider`, { api: api() });
    const grid = await screen.findByRole("table", {
      name: t("aio.breakdown", { group: t("aio.group_provider") }),
    });
    expect(await within(grid).findByText(t("aio.cache_saved"))).toBeTruthy();
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_spend.cache")?.input).toMatchObject({
        group_by: "provider",
      }),
    );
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

  it("offers the effort levels of the model a conversation goes to, its default marked", async () => {
    const { screen, user } = renderRoute(`${BASE}/conversations/cnv_2`, { api: api() });
    const effort = await screen.findByRole("combobox", { name: t("aio.effort") });
    // pinned to openai/gpt-4.1-mini, which the catalog does not list: every level, with the hint
    expect(screen.getByText(t("aio.effort_levels_unknown"))).toBeTruthy();
    await user.type(
      screen.getByPlaceholderText(t("aio.model_placeholder")),
      "anthropic/claude-opus-5-5",
    );
    await user.tab();
    await waitFor(() => expect(screen.queryByText(t("aio.effort_levels_unknown"))).toBeNull());
    await user.click(effort);
    const names = (await screen.findAllByRole("option")).map((o) => o.textContent);
    expect(names).toEqual([
      t("aio.effort_default"),
      "low",
      t("aio.effort_is_default", { level: "medium" }),
      "high",
      "xhigh",
      "max",
    ]);
  });

  it("creates a basic prompt with its text", async () => {
    const {
      screen,
      user,
      api: a,
    } = renderRoute(`${BASE}/prompts`, {
      api: api({
        "ai_prompts.create": (i) => ({ prompt: { id: "prm_9", slug: i.slug, type: "basic" } }),
      }),
    });
    await user.click(await screen.findByRole("button", { name: t("aio.new_prompt") }));
    await user.click(screen.getByRole("button", { name: t("aio.prompt_basic") }));
    expect(screen.queryByLabelText(t("aio.system_message"))).toBeNull();
    await user.type(screen.getByLabelText(t("aio.slug")), "tone");
    await user.type(screen.getByLabelText(t("aio.prompt_text")), "Be brief.");
    await user.click(screen.getByRole("button", { name: t("aio.create") }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_prompts.create")?.input).toEqual({
        project_id: "prj_app",
        slug: "tone",
        type: "basic",
        content: "Be brief.",
      }),
    );
  });

  it("edits a basic prompt's text and shows its placeholder", async () => {
    const {
      screen,
      user,
      api: a,
    } = renderRoute(`${BASE}/prompts/prm_5`, {
      api: api({ "ai_prompts.create_version": () => ({ id: "pvb_4", number: 4 }) }),
    });
    const text = await screen.findByLabelText(t("aio.prompt_text"));
    expect((text as HTMLTextAreaElement).value).toMatch(/^Write like Acme/);
    expect(await screen.findByText("%{ket:prompts:brand-tone}")).toBeTruthy();
    expect(await screen.findByText(/AI request templating is off in Production/)).toBeTruthy();
    await user.clear(text);
    await user.type(text, "Be kind.");
    await user.click(screen.getByRole("button", { name: t("aio.save_version") }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_prompts.create_version")?.input).toEqual({
        project_id: "prj_app",
        prompt: "brand-tone",
        content: "Be kind.",
      }),
    );
  });

  it("names a label that is set when production is not", async () => {
    const { screen } = renderRoute(`${BASE}/prompts/prm_5`, {
      api: api({
        "ai_prompts.get": () => ({
          prompt: {
            id: "prm_5",
            slug: "brand-tone",
            type: "basic",
            latest_version: 1,
            labels: [{ env_id: "env_production", label: "beta", version: 1 }],
          },
          version: { id: "pvb_1", number: 1, model: null, content: "Be kind." },
        }),
      }),
    });
    expect(await screen.findByText("%{ket:prompts:brand-tone@beta}")).toBeTruthy();
    expect(screen.queryByText(/No label in/)).toBeNull();
  });

  it("converts a managed prompt to basic from the page menu", async () => {
    const {
      screen,
      user,
      api: a,
    } = renderRoute(`${BASE}/prompts/prm_1`, {
      api: api({
        "ai_prompts.update": () => ({ id: "prm_1", slug: "support-reply", type: "basic" }),
      }),
    });
    await user.click(await screen.findByRole("button", { name: "More actions" }));
    await user.click(await screen.findByRole("menuitem", { name: t("aio.convert_to_basic") }));
    await user.click(await screen.findByRole("button", { name: t("aio.convert") }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_prompts.update")?.input).toEqual({
        project_id: "prj_app",
        prompt: "support-reply",
        type: "basic",
      }),
    );
  });

  it("runs the playground on the picked models", async () => {
    const { screen, user, api: a } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.type(await screen.findByLabelText(t("aio.model_n", { n: 1 })), "support-chat");
    await user.type(
      screen.getByLabelText(t("aio.message_n", { n: 1, role: t("aio.role_user") })),
      "Hello",
    );
    await user.click(screen.getByRole("button", { name: t("aio.run_col") }));
    await waitFor(() =>
      expect(a.calls.find((c) => c.name === "ai_playground.run")?.input).toMatchObject({
        targets: ["support-chat"],
        messages: [{ role: "user", content: "Hello" }],
        stream: true,
      }),
    );
    const results = screen.getByRole("region", { name: t("aio.results") });
    expect(await within(results).findByText(/double charge/)).toBeTruthy();
    expect(within(results).getByRole("link", { name: t("aio.open_in_log") })).toBeTruthy();
    // the model is remembered for the picker's recents
    expect(localStorage.getItem("ket:ai:recent-models:prj_app")).toBe('["support-chat"]');
  });

  it("streams each model's answer before the run returns", async () => {
    // the run id is random: all-zero bytes make it known
    vi.spyOn(crypto, "getRandomValues").mockImplementation((b) => b);
    const path = "/environments/env_production/ai/playground/runs/0000000000000000/stream";
    const m = api({ "ai_playground.run": () => new Promise(() => undefined) }, undefined, {
      [path]: async function* () {
        yield ev("ready", { run_id: "0000000000000000" });
        yield ev("delta", { index: 0, text: "Hel" });
        yield ev("result", {
          index: 0,
          model: "support-chat",
          ok: true,
          text: "Hello there",
          request_id: "air_1",
        });
      },
    });
    const { screen, user, api: a } = renderRoute(`${BASE}/playground`, { api: m });
    await user.type(await screen.findByLabelText(t("aio.model_n", { n: 1 })), "support-chat");
    await user.type(
      screen.getByLabelText(t("aio.message_n", { n: 1, role: t("aio.role_user") })),
      "Hi",
    );
    await user.click(screen.getByRole("button", { name: t("aio.run_col") }));
    expect(await screen.findByText("Hello there")).toBeTruthy();
    expect(a.calls.find((c) => c.name === "ai_playground.run")?.input).toMatchObject({
      run_id: "0000000000000000",
      stream: true,
    });
    vi.restoreAllMocks();
  });

  it("continues the conversation with an answer and fills variables on run", async () => {
    const { screen, user, api: a } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.type(await screen.findByLabelText(t("aio.model_n", { n: 1 })), "support-chat");
    await user.type(
      screen.getByLabelText(t("aio.message_n", { n: 1, role: t("aio.role_user") })),
      "Hi {{{{name}}",
    );
    const run = screen.getByRole("button", { name: t("aio.run_col") });
    expect(run).toHaveProperty("disabled", true);
    await user.type(screen.getByLabelText("name"), "Ada");
    await user.click(run);
    await user.click(await screen.findByRole("button", { name: t("aio.continue") }));
    expect(
      (
        screen.getByLabelText(
          t("aio.message_n", { n: 2, role: t("aio.role_assistant") }),
        ) as HTMLTextAreaElement
      ).value,
    ).toMatch(/double charge/);
    expect(a.calls.find((c) => c.name === "ai_playground.run")?.input).toMatchObject({
      messages: [{ role: "user", content: "Hi Ada" }],
    });
  });

  it("loads a preset into the editor", async () => {
    const { screen, user } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.click(await screen.findByRole("combobox", { name: /^Load/ }));
    await user.click(await screen.findByRole("option", { name: /^support-bot/ }));
    await waitFor(() =>
      expect((screen.getByLabelText(t("aio.model_n", { n: 1 })) as HTMLInputElement).value).toBe(
        "anthropic/claude-sonnet-4-5",
      ),
    );
    expect((screen.getByLabelText(t("aio.temperature")) as HTMLInputElement).value).toBe("0.2");
    expect(screen.getByText("top_k")).toBeTruthy();
    expect(screen.getByDisplayValue(/Acme's support assistant/)).toBeTruthy();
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

  describe("eval dataset tools (owner item 3g)", () => {
    const DS = `${BASE}/evals/datasets/eds_1`;
    const input = (a: { calls: { name: string; input: unknown }[] }, name: string) =>
      a.calls.filter((c) => c.name === name).map((c) => c.input);

    it("imports a Hugging Face split with the suggested column mapping", async () => {
      const { screen, user, api: a } = renderRoute(DS, { api: api() });
      await user.click(await screen.findByRole("button", { name: t("aio.import") }));
      await user.click(await screen.findByRole("menuitem", { name: t("aio.ds_import_hf") }));
      await user.type(screen.getByLabelText(t("aio.ds_hf_dataset")), "openai/gsm8k");
      await user.click(screen.getByRole("button", { name: t("aio.ds_load") }));
      const cols = await screen.findByRole("list", { name: t("aio.ds_columns") });
      expect(within(cols).getByText("difficulty")).toBeTruthy();
      await user.click(screen.getByRole("button", { name: /^Import .* rows$/ }));
      await waitFor(() =>
        expect(input(a, "ai_eval_datasets.hf_import")[0]).toMatchObject({
          dataset: "eds_1",
          hf_dataset: "openai/gsm8k",
          config: "main",
          split: "test",
          limit: 1000,
          sample: "first",
          mapping: { input: "question", expected: "answer", metadata: ["difficulty"] },
        }),
      );
    });

    it("dry-runs a deployed script, shows the diff, then applies into a new dataset", async () => {
      const {
        screen,
        user,
        api: a,
        router,
      } = renderRoute(DS, {
        api: api({}, ["ai:read", "ai:write", "scripts:read"]),
      });
      await user.click(await screen.findByRole("button", { name: t("aio.ds_preprocess") }));
      const dryRun = await screen.findByRole("button", { name: t("aio.ds_dry_run") });
      // the first deployed handler is picked once the handler list loads
      await waitFor(() => expect(dryRun).toHaveProperty("disabled", false));
      await user.click(dryRun);
      const diff = await screen.findByRole("list", { name: t("aio.ds_dry_run_result") });
      expect(within(diff).getByText(t("aio.ds_kind_split"))).toBeTruthy();
      expect(within(diff).getByText(t("aio.ds_kind_removed"))).toBeTruthy();
      expect(input(a, "ai_eval_datasets.preprocess")[0]).toMatchObject({
        script: "clean-tickets",
        batch_size: 50,
        dry_run: true,
        sample: 10,
      });
      await user.click(screen.getByRole("button", { name: t("aio.ds_apply") }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(`${BASE}/evals/datasets/eds_4`),
      );
      expect(input(a, "ai_eval_datasets.preprocess")[1]).not.toHaveProperty("dry_run");
    });

    it("shows a copy's origin and running job; delete sits in the ⋯ menu", async () => {
      const { screen, user } = renderRoute(`${BASE}/evals/datasets/eds_4`, { api: api() });
      expect(await screen.findByText("Preprocessing 60%")).toBeTruthy();
      expect(screen.getByRole("link", { name: "support-golden" })).toBeTruthy();
      expect(screen.getByRole("button", { name: t("aio.ds_preprocess") })).toHaveProperty(
        "disabled",
        true,
      );
      expect(screen.queryByRole("button", { name: t("aio.delete") })).toBeNull();
      await user.click(screen.getByRole("button", { name: t("page.more_actions") }));
      expect(await screen.findByRole("menuitem", { name: t("aio.delete_dataset") })).toBeTruthy();
    });

    it("uploads an externally processed JSONL as a new dataset, 1000 lines a call", async () => {
      const {
        screen,
        user,
        api: a,
      } = renderRoute(DS, {
        api: api({
          "ai_eval_datasets.create": (i) => ({ id: "eds_9", slug: i.slug, item_count: 0 }),
          "ai_eval_datasets.import": (i) => ({
            item_ids: String(i.data)
              .trim()
              .split("\n")
              .map((_, k) => `edi_${k}`),
          }),
        }),
      });
      await user.click(await screen.findByRole("button", { name: t("aio.ds_external") }));
      expect(await screen.findByText(/support-golden\.out\.jsonl/)).toBeTruthy();
      const lines = Array.from({ length: 1500 }, (_, i) => `{"input":"q${i}"}`).join("\n");
      await user.upload(
        screen.getByLabelText(t("aio.choose_file")),
        new File([lines], "out.jsonl", { type: "application/jsonl" }),
      );
      await user.click(screen.getByRole("button", { name: t("aio.ds_import_as_new") }));
      await waitFor(() => expect(input(a, "ai_eval_datasets.import")).toHaveLength(2));
      expect(input(a, "ai_eval_datasets.create")[0]).toMatchObject({ slug: "support-golden-v2" });
    });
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

  it("blocks playground runs with an out-of-range temperature", async () => {
    const { screen, user } = renderRoute(`${BASE}/playground`, { api: api() });
    await user.type(await screen.findByLabelText(t("aio.model_n", { n: 1 })), "support-chat");
    await user.type(
      screen.getByLabelText(t("aio.message_n", { n: 1, role: t("aio.role_user") })),
      "Hello",
    );
    const run = screen.getByRole("button", { name: t("aio.run_col") });
    await user.type(screen.getByLabelText(t("aio.temperature")), "abc");
    expect(run).toHaveProperty("disabled", true);
    expect(screen.getByText(t("aio.range", { min: 0, max: 2 }))).toBeTruthy();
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
    const { screen } = renderRoute(`${BASE}/spend/explore?group=user`, {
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
