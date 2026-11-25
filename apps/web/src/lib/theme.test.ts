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

describe("theme bases and accents", () => {
  it("stores the base and accent as <html> data attributes; defaults remove them", async () => {
    const { setBase, setAccent, getBase, getAccent } = await import("./theme");
    setBase("slate");
    setAccent("green");
    expect(document.documentElement.dataset.base).toBe("slate");
    expect(document.documentElement.dataset.accent).toBe("green");
    expect([getBase(), getAccent()]).toEqual(["slate", "green"]);
    setBase("default");
    setAccent("indigo");
    expect(document.documentElement.dataset.base).toBeUndefined();
    expect(localStorage.getItem("ket:theme:accent")).toBeNull();
    localStorage.setItem("ket:theme:base", "bogus");
    expect(getBase()).toBe("default");
  });
});
