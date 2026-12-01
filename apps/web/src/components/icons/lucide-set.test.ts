import { describe, expect, it } from "vitest";
import { LUCIDE, LUCIDE_NAMES } from "./lucide-set";

describe("lucide set", () => {
  it("has every installed icon by name, aliases included, canonical names listed", () => {
    expect(LUCIDE_NAMES.length).toBeGreaterThan(1500);
    expect(LUCIDE.get("rocket")).toBeTruthy();
    expect(LUCIDE_NAMES).toContain("chart-line");
    // an alias file draws too, but is not listed
    expect(LUCIDE.get("alarm-check")).toBeTruthy();
    expect(LUCIDE_NAMES).not.toContain("alarm-check");
  });

  it("splits into parts that together hold every icon file", () => {
    const files = import.meta.glob("/node_modules/lucide-react/dist/esm/icons/*.mjs");
    // all but index.mjs, which imports every icon
    expect(LUCIDE.size).toBe(Object.keys(files).length - 1);
    expect(LUCIDE.has("index")).toBe(false);
  });
});
