import { afterEach, describe, expect, test, vi } from "vitest";
import { heatmapsPlugin } from "../src/autocapture/heatmaps.ts";
import { fakeApi } from "./plugin-api.ts";

const click = (x: number, y: number, target: Element = document.body) =>
  target.dispatchEvent(
    new MouseEvent("click", { clientX: x, clientY: y, bubbles: true, detail: 1 }),
  );

const points = (api: ReturnType<typeof fakeApi>["api"], i = 0) =>
  api.capture.mock.calls[i][1].$heatmap_points;

afterEach(() => {
  document.body.innerHTML = "";
  history.replaceState(null, "", "/");
});

describe("heatmaps", () => {
  test("buffers every click and sends one $heatmap on hide with viewport-relative x", () => {
    vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(1000);
    const f = fakeApi();
    heatmapsPlugin(f.api);
    const div = document.createElement("div");
    document.body.append(div);
    click(250, 40, div);
    click(2000, 10); // outside the viewport: clamped
    expect(f.api.capture).not.toHaveBeenCalled();
    f.hide();
    expect(f.api.capture).toHaveBeenCalledTimes(1);
    const [name, props] = f.api.capture.mock.calls[0];
    expect(name).toBe("$heatmap");
    expect(props.$viewport_width).toBe(1000);
    expect(props.$current_url).toBe(location.href);
    expect(typeof props.$doc_height).toBe("number");
    expect(props.$heatmap_points).toEqual([
      [250, 40, 1],
      [1000, 10, 1],
    ]);
    f.hide(); // nothing new: no empty event
    expect(f.api.capture).toHaveBeenCalledTimes(1);
  });

  test("y is the document y, so scrolling does not move points", () => {
    vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(800);
    vi.stubGlobal("scrollY", 500);
    const f = fakeApi();
    heatmapsPlugin(f.api);
    click(400, 100);
    f.hide();
    expect(points(f.api)).toEqual([[500, 600, 1]]);
  });

  test("a viewport width change starts a new event", () => {
    vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(1000);
    const f = fakeApi();
    heatmapsPlugin(f.api);
    click(500, 1);
    vi.spyOn(document.documentElement, "clientWidth", "get").mockReturnValue(500);
    click(250, 1);
    f.hide();
    expect(f.api.capture.mock.calls.map((c) => c[1].$viewport_width)).toEqual([1000, 500]);
    expect(points(f.api, 1)).toEqual([[500, 1, 1]]);
  });

  test("three clicks within 1 s and 30 px make the third a rage click", () => {
    const f = fakeApi();
    heatmapsPlugin(f.api);
    click(100, 100);
    f.advance(200);
    click(110, 105);
    f.advance(200);
    click(120, 110);
    f.advance(2000);
    click(120, 110); // too late
    f.hide();
    expect(points(f.api).map((p: number[]) => p[2])).toEqual([1, 1, 2, 1]);
  });

  test("sends every 10 s and at 200 points", () => {
    vi.useFakeTimers();
    const f = fakeApi();
    heatmapsPlugin(f.api);
    click(1, 1);
    vi.advanceTimersByTime(10_000);
    expect(f.api.capture).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(10_000); // empty buffer: nothing
    expect(f.api.capture).toHaveBeenCalledTimes(1);
    for (let i = 0; i < 200; i++) {
      f.advance(2000);
      click(i, i);
    }
    expect(f.api.capture).toHaveBeenCalledTimes(2);
    expect(points(f.api, 1)).toHaveLength(200);
  });

  test("a new page starts a new buffer with its own url", () => {
    const f = fakeApi();
    heatmapsPlugin(f.api);
    const first = location.href;
    click(1, 1);
    history.pushState(null, "", "/other");
    click(2, 2);
    f.hide();
    expect(f.api.capture.mock.calls.map((c) => c[1].$current_url)).toEqual([first, location.href]);
    expect(points(f.api, 1)).toEqual([[expect.any(Number), 2, 1]]);
  });

  test("opted-out subtrees are excluded", () => {
    const f = fakeApi();
    heatmapsPlugin(f.api);
    document.body.innerHTML =
      '<div data-ket-no-capture><span id="a"></span></div><p class="ket-no-capture" id="b"></p>';
    click(1, 1, document.getElementById("a") as Element);
    click(1, 1, document.getElementById("b") as Element);
    f.hide();
    expect(f.api.capture).not.toHaveBeenCalled();
  });

  test("teardown removes the listener, timer and hide hook", () => {
    vi.useFakeTimers();
    const f = fakeApi();
    const off = heatmapsPlugin(f.api) as () => void;
    off();
    expect(f.hideCount()).toBe(0);
    click(1, 1);
    vi.advanceTimersByTime(10_000);
    f.hide();
    expect(f.api.capture).not.toHaveBeenCalled();
  });

  test("switch off: nothing is installed", () => {
    const f = fakeApi({ heatmaps: false });
    expect(heatmapsPlugin(f.api)).toBeUndefined();
    click(1, 1);
    f.hide();
    expect(f.hideCount()).toBe(0);
    expect(f.api.capture).not.toHaveBeenCalled();
  });
});
