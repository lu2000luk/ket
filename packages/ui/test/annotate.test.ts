import { describe, expect, test } from "vitest";
import { arrowHead, pixelate, rectOf } from "../src/feedback/annotate.ts";
import { strings } from "../src/feedback/i18n.ts";
import { iconOf, subset } from "../src/feedback/widget.ts";

describe("annotation helpers", () => {
  test("pixelate averages each block, so detail under a blur box is gone", () => {
    // 2×1 pixels: black and white → both mid grey with a 2 px block
    const px = new Uint8ClampedArray([0, 0, 0, 255, 255, 255, 255, 255]);
    pixelate(px, 2, 1, 2);
    expect([...px]).toEqual([128, 128, 128, 255, 128, 128, 128, 255]);
    // a block larger than the area is cut at the edge
    const one = new Uint8ClampedArray([10, 20, 30, 40]);
    pixelate(one, 1, 1, 16);
    expect([...one]).toEqual([10, 20, 30, 40]);
  });

  test("rectOf normalizes and clamps the drag; empty drags give null", () => {
    expect(rectOf([50, 40], [10, 10], 100, 100)).toEqual([10, 10, 40, 30]);
    expect(rectOf([-5, -5], [200, 20], 100, 100)).toEqual([0, 0, 100, 20]);
    expect(rectOf([3, 3], [3.2, 9], 100, 100)).toBeNull();
  });

  test("arrowHead barbs sit behind the tip, mirrored around the shaft", () => {
    const [l, r] = arrowHead([0, 0], [100, 0], 10);
    expect(l[0]).toBeCloseTo(r[0]);
    expect(l[0]).toBeLessThan(100);
    expect(l[1]).toBeCloseTo(-r[1]);
  });
});

describe("widget helpers", () => {
  test("subset keeps the configured items in the asked order, else all", () => {
    expect(subset(["a", "b", "c"], ["c", "x", "a"], (k) => k)).toEqual(["c", "a"]);
    expect(subset(["a", "b"], ["x"], (k) => k)).toEqual(["a", "b"]);
    expect(subset(["a", "b"], undefined, (k) => k)).toEqual(["a", "b"]);
  });

  test("icons: built-in names, emoji as is, unknown names hidden", () => {
    expect(iconOf("thumbs-up")).toBe("👍");
    expect(iconOf("🎉")).toBe("🎉");
    expect(iconOf("rocket")).toBe("");
    expect(iconOf(undefined)).toBe("");
  });

  test("strings: primary subtag, English fallback, overrides", () => {
    expect(strings("fr-CA").send).toBe("Envoyer");
    expect(strings("xx").send).toBe("Send");
    expect(strings("es", { kinds: { bug: "Fallo" } }).kinds).toMatchObject({
      bug: "Fallo",
      idea: "Idea",
    });
  });
});
