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

describe("theme triples (DESIGN.md Color → Derivation)", () => {
  it("writes a personal theme's variables inline and caches them for the first paint", async () => {
    const { setTheme, setTriple } = await import("./theme");
    const { DEFAULT_LIGHT, derive } = await import("./theme-derive");
    const el = document.documentElement;
    setTheme("light");
    const high = { ...DEFAULT_LIGHT, contrast: 80 };
    setTriple("light", high);
    expect(el.style.getPropertyValue("--gray-600")).toBe(derive(high).vars["--gray-600"]);
    expect(localStorage.getItem("ket:theme:light:css")).toContain("--gray-600:");
    setTriple("light", null);
    expect(el.style.getPropertyValue("--gray-600")).toBe("");
    expect(localStorage.getItem("ket:theme:light")).toBeNull();
    expect(localStorage.getItem("ket:theme:light:css")).toBeNull();
  });

  it("puts a preset in the slot of its kind and switches the mode to it", async () => {
    const { applyPreset, getTheme, presetOf, setTheme } = await import("./theme");
    setTheme("light");
    applyPreset("midnight");
    expect(getTheme()).toBe("dark");
    expect(presetOf("dark")).toBe("midnight");
    expect(presetOf("light")).toBe("light");
    expect(document.documentElement.classList.contains("dark")).toBe(true);
    setTheme("system");
    applyPreset("paper");
    expect(getTheme()).toBe("system");
    expect(presetOf("light")).toBe("paper");
    // system mode showing the light slot (jsdom has no dark OS): a dark preset switches the mode so it shows
    applyPreset("plum");
    expect(getTheme()).toBe("dark");
    expect(presetOf("dark")).toBe("plum");
  });

  it("keeps a triple in its slot and ignores garbage", async () => {
    const { getTriple, setTriple } = await import("./theme");
    const { DEFAULT_DARK, DEFAULT_LIGHT } = await import("./theme-derive");
    setTriple("light", { ...DEFAULT_LIGHT, background: [0.1, 0, 0] });
    expect(getTriple("light").background[0]).toBe(0.9);
    localStorage.setItem("ket:theme:dark", "{nope");
    expect(getTriple("dark")).toEqual(DEFAULT_DARK);
    localStorage.setItem(
      "ket:theme:dark",
      JSON.stringify({ background: [1, 2], accent: [], contrast: 1 }),
    );
    expect(getTriple("dark")).toEqual(DEFAULT_DARK);
  });
});
