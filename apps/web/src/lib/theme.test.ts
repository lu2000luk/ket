import { describe, expect, it } from "vitest";
import { apply, getDensity, getTheme, setDensity, setTheme } from "./theme";

describe("theme (08 §2.11)", () => {
  it("stores the choice and toggles html classes", () => {
    expect(getTheme()).toBe("system");
    setTheme("dark");
    expect(localStorage.getItem("ket:theme")).toBe("dark");
    expect(document.documentElement.classList.contains("dark")).toBe(true);
    setTheme("light");
    expect(document.documentElement.classList.contains("dark")).toBe(false);
    setDensity("compact");
    expect(getDensity()).toBe("compact");
    expect(document.documentElement.classList.contains("density-compact")).toBe(true);
    localStorage.clear();
    apply();
    expect(document.documentElement.classList.contains("density-compact")).toBe(false);
  });
});
