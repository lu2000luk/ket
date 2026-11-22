import { describe, expect, it } from "vitest";
import {
  describeServe,
  type EnvState,
  editableState,
  evenSplit,
  FULL,
  parseIds,
  sdkSnippet,
  splitTotal,
  statePatch,
  validValue,
  withServe,
} from "./flags";

const state: EnvState = {
  off_variant: "off",
  default_serve: { variant: "off" },
  rules: [{ id: "r1", expr: "true", serve: "on", kir: true, locality: "local" }],
  targets: {},
  prerequisites: [],
  bucket_by: "user",
  track_exposures: true,
  hook_enabled: false,
  allow_user_overrides: false,
  allow_script_control: false,
};

describe("flag helpers", () => {
  it("splits 100000 evenly with the remainder first", () => {
    expect(evenSplit(["a", "b", "c"])).toEqual([
      ["a", 33334],
      ["b", 33333],
      ["c", 33333],
    ]);
    expect(splitTotal(evenSplit(["a", "b", "c"]))).toBe(FULL);
    expect(evenSplit([])).toEqual([]);
  });

  it("patches only changed state fields, ignoring compiled rule fields", () => {
    expect(statePatch(state, editableState(state))).toEqual({});
    const draft = { ...editableState(state), bucket_by: "anonymous" };
    expect(statePatch(state, draft)).toEqual({ bucket_by: "anonymous" });
    // an empty condition is sent as the server default `true`
    const added = {
      ...editableState(state),
      rules: [...editableState(state).rules, { id: "r2", expr: " ", serve: "off" }],
    };
    expect(statePatch(state, added).rules?.[1]).toEqual({ id: "r2", expr: "true", serve: "off" });
  });

  it("switches a rule between a variant and a rollout", () => {
    const r = { id: "r1", expr: "x", serve: "on" };
    expect(withServe(r, { rollout: 5000, split: [["on", FULL]] })).toEqual({
      id: "r1",
      expr: "x",
      rollout: 5000,
      split: [["on", FULL]],
    });
    expect(withServe({ id: "r1", rollout: 1, split: [] }, { variant: "off" })).toEqual({
      id: "r1",
      serve: "off",
    });
    expect(
      describeServe({
        rollout: 25000,
        split: [
          ["on", 50000],
          ["off", 50000],
        ],
      }),
    ).toBe("25% → on 50% / off 50%");
  });

  it("checks values per type and parses id lists", () => {
    expect(validValue("integer", 2)).toBe(true);
    expect(validValue("integer", 2.5)).toBe(false);
    expect(validValue("enum", "m", ["s", "m"])).toBe(true);
    expect(validValue("enum", "x", ["s", "m"])).toBe(false);
    expect(validValue("json", null)).toBe(true);
    expect(parseIds(" a\nb, a\n\n c ")).toEqual(["a", "b", "c"]);
  });

  it("writes the SDK call for the type", () => {
    expect(sdkSnippet({ key: "k", value_type: "boolean", variants: [] }).js).toBe(
      'ket.flags.isEnabled("k")',
    );
    expect(
      sdkSnippet({ key: "cfg", value_type: "json", variants: [{ key: "a", value: { x: 1 } }] })
        .react,
    ).toBe('const config = useConfig("cfg", {"x":1});');
  });
});
