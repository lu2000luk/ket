// The rule the edge applies to an event name (mirrors Ket.Ingest.EventRules.match/2).
import { describe, expect, it } from "vitest";
import { type EventPermission, ruleFor } from "./send-permissions";

const rule = (pattern: string): EventPermission => ({
  pattern,
  senders: null,
  allow: [],
  schema: null,
  rate_limit: null,
  enabled: true,
});

describe("ruleFor", () => {
  it("prefers the exact name, then the longest glob; $ built-ins only match $ globs", () => {
    const rules = [rule("*"), rule("billing.*"), rule("billing.paid"), rule("$*")];
    expect(ruleFor(rules, "billing.paid")?.pattern).toBe("billing.paid");
    expect(ruleFor(rules, "billing.refund")?.pattern).toBe("billing.*");
    expect(ruleFor(rules, "signup")?.pattern).toBe("*");
    expect(ruleFor(rules, "$pageview")?.pattern).toBe("$*");
    expect(ruleFor([rule("*")], "$pageview")).toBeUndefined();
    expect(ruleFor([rule("a.b")], "aXb")).toBeUndefined();
  });
});
