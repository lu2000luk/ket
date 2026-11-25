import { describe, expect, it } from "vitest";
import { identicon, initialsOf, loadIdenticons, normalizeSeed, personSeed } from "./identicon";

describe("identicons (DiceBear glass, rendered locally)", () => {
  it("gives the same seed the same data URI and different names different ones", async () => {
    const draw = await loadIdenticons();
    const a = identicon("Ada Lovelace", 24, draw);
    expect(a).toMatch(/^data:image\/svg\+xml/);
    expect(identicon("Ada Lovelace", 24, draw)).toBe(a);
    // trimmed and lowercased: one name, one icon
    expect(identicon("  ada lovelace ", 24, draw)).toBe(a);
    expect(identicon("Grace Hopper", 24, draw)).not.toBe(a);
    expect(identicon("Acme Inc", 24, draw)).not.toBe(identicon("Globex", 24, draw));
  });

  it("seeds people by name, then email, then id, and spells initials", () => {
    expect(personSeed({ name: " Ada ", email: "a@x.io", id: "mem_1" })).toBe("ada");
    expect(personSeed({ name: null, email: "A@X.io", id: "mem_1" })).toBe("a@x.io");
    expect(personSeed({ id: "mem_1" })).toBe("mem_1");
    expect(normalizeSeed(" Acme ")).toBe("acme");
    expect(initialsOf("Ada Lovelace")).toBe("AL");
    expect(initialsOf("Acme Inc", 1)).toBe("A");
    expect(initialsOf("")).toBe("?");
  });
});
