// The playground's pure helpers (owner item 3e): parameters from catalog capabilities, the parameter form, the
// message editor, variables, and the model picker's recents.
import { beforeEach, describe, expect, it } from "vitest";
import { readRecent, rememberRecent, suggestions } from "@/components/ai/model-combobox";
import type { CatalogModel } from "@/lib/ai";
import {
  EMPTY_PARAMS,
  fillVariables,
  fromParams,
  fromTemplate,
  newRunId,
  paramSupport,
  toParams,
  toTemplate,
  variablesOf,
} from "@/lib/playground";

const sonnet: CatalogModel["data"] = {
  capabilities: ["reasoning", "sampling_params"],
  effort_levels: ["low", "high"],
  default_effort: "high",
  max_output: 64_000,
};
const mini: CatalogModel["data"] = {
  capabilities: ["reasoning", "json_schema"],
  effort_levels: ["minimal", "low"],
  max_output: 128_000,
};

describe("parameter support", () => {
  it("offers what any chosen model takes and names the models that ignore it", () => {
    const s = paramSupport([
      ["ant/sonnet", sonnet],
      ["oai/mini", mini],
    ]);
    expect(s.sampling).toBe(true);
    // the union of the models' levels, lowest first; their defaults differ, so none is marked
    expect(s.efforts).toEqual(["minimal", "low", "high"]);
    expect(s).toMatchObject({ effortsKnown: true, defaultEffort: null });
    expect(paramSupport([["ant/sonnet", sonnet]])).toMatchObject({
      efforts: ["low", "high"],
      defaultEffort: "high",
    });
    expect(s.json).toBe(true);
    expect(s.maxOutput).toBe(64_000);
    expect(s.notFor).toEqual({ sampling: ["oai/mini"], efforts: [], json: ["ant/sonnet"] });
  });

  it("offers every control for a model the catalog does not describe, and keeps a loaded preset's fields", () => {
    const s = paramSupport([["support-chat", null]]);
    expect(s).toMatchObject({
      sampling: true,
      efforts: ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
      effortsKnown: false,
      json: true,
      maxOutput: null,
      unknown: true,
    });
    expect(paramSupport([["oai/mini", mini]]).sampling).toBe(false);
    // nothing picked yet: everything
    expect(paramSupport([])).toMatchObject({ sampling: true, json: true, unknown: true });
    // an alias next to a known model: the known model's gaps are still named
    expect(
      paramSupport([
        ["support-chat", null],
        ["ant/sonnet", sonnet],
      ]).notFor.json,
    ).toEqual(["ant/sonnet"]);
    const loaded = fromParams({
      response_format: { type: "json_object" },
      reasoning_effort: "xhigh",
    });
    expect(toParams(loaded, s).params).toEqual({
      response_format: { type: "json_object" },
      reasoning_effort: "xhigh",
    });
    // a reasoning model with unknown levels: every level, flagged for the hint
    expect(paramSupport([["x/r", { capabilities: ["reasoning"] }]])).toMatchObject({
      efforts: ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
      effortsKnown: false,
    });
  });
});

describe("parameter form", () => {
  const all = paramSupport([
    ["a", sonnet],
    ["b", mini],
  ]);

  it("sends only valid fields the models take, in OpenAI Chat names", () => {
    const form = {
      ...EMPTY_PARAMS,
      temperature: "0.3",
      max_tokens: "200",
      reasoning_effort: "minimal",
      json: true,
      stop: "END\n\n###\nA\nB\nC",
      extra: { top_k: 40 },
    };
    expect(toParams(form, all)).toEqual({
      params: {
        top_k: 40,
        temperature: 0.3,
        max_tokens: 200,
        stop: ["END", "###", "A", "B"],
        reasoning_effort: "minimal",
        response_format: { type: "json_object" },
      },
      bad: [],
    });
    // a model without sampling: temperature and stop are left out, not rejected
    const noSampling = paramSupport([["b", mini]]);
    expect(toParams({ ...form, json: false }, noSampling).params).toEqual({
      top_k: 40,
      max_tokens: 200,
      reasoning_effort: "minimal",
    });
  });

  it("flags out-of-range and non-integer values", () => {
    expect(
      toParams({ ...EMPTY_PARAMS, temperature: "3", max_tokens: "1.5", top_p: "x", seed: "7" }, all)
        .bad,
    ).toEqual(["temperature", "top_p", "max_tokens"]);
  });

  it("reads a preset's params back into the form, keeping unknown fields", () => {
    const f = fromParams({
      temperature: 0.2,
      stop: ["a", "b"],
      response_format: { type: "json_object" },
      reasoning_effort: "high",
      plugins: [{ id: "web" }],
    });
    expect(f).toMatchObject({
      temperature: "0.2",
      stop: "a\nb",
      json: true,
      reasoning_effort: "high",
      extra: { plugins: [{ id: "web" }] },
    });
    expect(toParams(f, all).params).toMatchObject({ plugins: [{ id: "web" }], temperature: 0.2 });
  });
});

describe("messages", () => {
  it("splits a template into the system text and turns, and back", () => {
    const e = fromTemplate([
      { role: "system", content: "Be brief." },
      { role: "developer", content: "JSON only." },
      { role: "user", content: "Hi" },
      { role: "assistant", content: "Hello" },
    ]);
    expect(e.system).toBe("Be brief.\n\nJSON only.");
    expect(e.turns).toEqual([
      { role: "user", content: "Hi" },
      { role: "assistant", content: "Hello" },
    ]);
    expect(toTemplate(e.system, [...e.turns, { role: "user", content: "  " }])).toEqual([
      { role: "system", content: "Be brief.\n\nJSON only." },
      { role: "user", content: "Hi" },
      { role: "assistant", content: "Hello" },
    ]);
    expect(fromTemplate([]).turns).toEqual([{ role: "user", content: "" }]);
  });

  it("lists and fills {{variables}} like the server's prompt grammar", () => {
    const ms = [
      { role: "system", content: "You help {{ user.name }}." },
      { role: "user", content: "{{question}} {{question}} {{ 1bad }}" },
    ];
    expect(variablesOf(ms)).toEqual(["user.name", "question"]);
    expect(fillVariables(ms, { question: "Why?" })).toEqual([
      { role: "system", content: "You help {{ user.name }}." },
      { role: "user", content: "Why? Why? {{ 1bad }}" },
    ]);
  });

  it("makes 16 hex character run ids", () => {
    expect(newRunId()).toMatch(/^[0-9a-f]{16}$/);
  });
});

describe("model recents", () => {
  beforeEach(() => localStorage.clear());

  it("keeps the newest picks first, once each, at most 6", () => {
    rememberRecent("prj", ["a", "b"]);
    rememberRecent("prj", ["c", "a"]);
    expect(readRecent("prj")).toEqual(["c", "a", "b"]);
    rememberRecent("prj", ["1", "2", "3", "4", "5"]);
    expect(readRecent("prj")).toEqual(["1", "2", "3", "4", "5", "c"]);
    expect(readRecent(undefined)).toEqual([]);
    localStorage.setItem("ket:ai:recent-models:bad", "{");
    expect(readRecent("bad")).toEqual([]);
  });

  it("lists matching recents before aliases and catalog rows, each name once", () => {
    const row = { model: "oai/gpt", upstream_model: "gpt" } as CatalogModel;
    const out = suggestions("", false, [row], [{ slug: "smart" }], ["oai/gpt", "smart"]);
    expect(out.map((s) => [s.value, !!s.recent])).toEqual([
      ["oai/gpt", true],
      ["smart", true],
    ]);
    // the catalog rows come filtered by the server; a recent that does not match is left out
    expect(
      suggestions("sm", false, [row], [{ slug: "smart" }], ["oai/gpt"]).map((s) => [
        s.value,
        !!s.recent,
      ]),
    ).toEqual([
      ["smart", false],
      ["oai/gpt", false],
    ]);
  });
});
