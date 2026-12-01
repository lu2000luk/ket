import { readdirSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { describe, expect, it } from "vitest";
import { LUCIDE_ALIASES, LUCIDE_NAMES, lucideNode } from "./lucide-set";

describe("lucide set", () => {
  it("has every installed icon by name as data, aliases resolved, canonical names listed", () => {
    expect(LUCIDE_NAMES.length).toBeGreaterThan(1500);
    expect(lucideNode("rocket")?.[0][0]).toBe("path");
    expect(LUCIDE_NAMES).toContain("chart-line");
    expect(LUCIDE_NAMES).toEqual([...LUCIDE_NAMES].sort());
    // an alias draws its icon, but is not listed
    expect(lucideNode("alarm-check")).toBe(lucideNode("alarm-clock-check"));
    expect(LUCIDE_NAMES).not.toContain("alarm-check");
    expect(lucideNode("no-such-icon")).toBeUndefined();
    expect(lucideNode("constructor")).toBeUndefined();
  });

  it("covers every icon file of the installed lucide-react", () => {
    const dir = join(
      dirname(createRequire(import.meta.url).resolve("lucide-react")),
      "../esm/icons",
    );
    const files = readdirSync(dir).filter((f) => f.endsWith(".mjs") && f !== "index.mjs");
    expect(LUCIDE_NAMES.length + Object.keys(LUCIDE_ALIASES).length).toBe(files.length);
  });
});
