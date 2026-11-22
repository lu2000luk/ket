import { describe, expect, it } from "vitest";
import { initials } from "./user-menu";

const m = (name: string | null, email = "ada@example.com") =>
  ({ member: { name, email } }) as Parameters<typeof initials>[0];

describe("initials", () => {
  it("takes code points, falls back to the email, then ?", () => {
    expect(initials(m("Ada Lovelace"))).toBe("AL");
    expect(initials(m("😀 Ada"))).toBe("😀A");
    expect(initials(m("Ωμέγα"))).toBe("Ω");
    expect(initials(m(null))).toBe("AE");
    expect(initials(m("...", "..."))).toBe("?");
  });
});
