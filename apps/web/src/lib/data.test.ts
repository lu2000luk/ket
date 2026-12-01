import { describe, expect, it } from "vitest";
import { completeRules } from "@/components/data/rules-editor";
import {
  joinCsvPages,
  joinPages,
  parseValue,
  ruleText,
  ruleValue,
  tailUrl,
  userLabel,
} from "./data";

describe("data helpers", () => {
  it("joins list pages: arrays concatenated, the rest from the last page", () => {
    expect(
      joinPages([
        { rules: [1, 2], next: "a", total: 3 },
        { rules: [3], next: null, total: 3 },
      ]),
    ).toEqual({ rules: [1, 2, 3], next: null, total: 3 });
    expect(joinPages([])).toEqual({});
  });

  it("parses typed values: JSON when it parses, else text", () => {
    expect(parseValue("42")).toBe(42);
    expect(parseValue("true")).toBe(true);
    expect(parseValue('{"a":1}')).toEqual({ a: 1 });
    expect(parseValue("pro")).toBe("pro");
    expect(parseValue("  ")).toBe("");
  });

  it("converts rule text per operator and back", () => {
    expect(ruleValue("in", "a, 2, ,b")).toEqual(["a", 2, "b"]);
    expect(ruleValue("between", "1, 5")).toEqual([1, 5]);
    expect(ruleValue("gte", "3")).toBe(3);
    expect(ruleValue("is_set", "x")).toBeUndefined();
    expect(ruleValue("after", " 2026-03-01 ")).toBe("2026-03-01");
    expect(ruleText(["a", 2])).toBe("a, 2");
    expect(ruleText(undefined)).toBe("");
  });

  it("never turns an empty or half-typed number into 0, and leaves such rules out", () => {
    expect(ruleValue("gt", "")).toBeUndefined();
    expect(ruleValue("gt", "abc")).toBeUndefined();
    expect(ruleValue("between", "1,")).toBeUndefined();
    expect(ruleValue("between", "1")).toBeUndefined();
    const rules = [
      { scope: "event", prop: "n", op: "gt", value: ruleValue("gt", "") },
      { scope: "event", prop: "n", op: "is_set" },
      { scope: "event", prop: "n", op: "lt", value: 0 },
    ];
    expect(completeRules(rules).map((r) => r.op)).toEqual(["is_set", "lt"]);
  });

  it("labels a user by app id, then email, never a masked value", () => {
    expect(userLabel({ user_id: "usr_1", app_user_id: "42", properties: {} })).toBe("42");
    expect(
      userLabel({
        user_id: "usr_1",
        app_user_id: null,
        properties: { email: "[pii]", name: "Ada" },
      }),
    ).toBe("Ada");
    expect(userLabel({ user_id: "usr_1", app_user_id: null, properties: {} })).toBe("usr_1");
  });

  it("joins CSV export pages: one header, no blank line at page breaks", () => {
    expect(joinCsvPages(["id,n\r\na,1\r\n", "id,n\r\nb,2\r\n", "id,n\r\n"])).toBe(
      "id,n\r\na,1\r\nb,2\r\n",
    );
  });

  it("builds the tail URL with server-side filters", () => {
    expect(
      tailUrl("env_1", {
        events: ["a", "b"],
        user: "usr_1",
        props: [{ scope: "event", prop: "plan", op: "eq", value: "pro" }],
      }),
    ).toBe(
      "/api/v1/environments/env_1/events/tail?event%5B%5D=a&event%5B%5D=b&user=usr_1&props=%5B%5B%22plan%22%2C%22eq%22%2C%22pro%22%5D%5D",
    );
  });
});
