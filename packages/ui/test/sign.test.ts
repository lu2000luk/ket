import { readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
// @ts-expect-error a plain node script without types
import { files, OUT } from "../scripts/sign.mjs";
import { length, type Point, path, SIZE, toStroke } from "../src/sign/ink.ts";

test("the committed browser files are current", async () => {
  for (const [name, text] of Object.entries((await files()) as Record<string, string>))
    expect(readFileSync(join(OUT, name), "utf8"), `run pnpm --filter @ket/ui sign (${name})`).toBe(
      text,
    );
});

test("strokes: rounded, inside the area, thinned out, never empty", () => {
  expect(toStroke([[10.123, 5]])).toEqual([[10.1, 5]]);
  expect(
    toStroke([
      [-5, 999],
      [0.2, 500],
      [700, 20],
    ]),
  ).toEqual([
    [0, SIZE[1]],
    [SIZE[0], 20],
  ]);
  const long = toStroke(Array.from({ length: 3000 }, (_, i): Point => [i % 600, (i * 7) % 190]));
  expect(long.length).toBeLessThanOrEqual(401);
  expect(
    length([
      [0, 0],
      [3, 4],
      [3, 10],
    ]),
  ).toBe(11);
  expect(
    path([
      [[1, 2]],
      [
        [0, 0],
        [10, 0],
        [10, 10],
      ],
    ]),
  ).toBe("M1,2L1,2M0,0Q10,0 10,5L10,10");
});

// the parts of the server's page (KetWeb.LegalPages.Html) the script works on
const page = `
<article><span class="box mine" data-fill="signature"><i></i></span><span class="box mine" data-fill="initials"><i></i></span>
<span class="box mine" data-fill="date_signed"><i></i></span></article>
<form data-sign data-draw-error="Draw your whole signature."><input name="name" value="Erika Muster">
<div class="switch" hidden><input type="radio" name="kind" value="typed" checked><input type="radio" name="kind" value="drawn"></div>
<fieldset data-typed><input type="radio" name="hand" value="flow" checked><input type="radio" name="hand" value="ink"><span data-name>Erika Muster</span></fieldset>
<div data-drawn hidden><canvas></canvas><button type="button" data-undo disabled></button><button type="button" data-clear disabled></button>
<input type="hidden" name="strokes"><p id="e-strokes"></p></div><input name="initials" value="EM"><button>Sign</button></form>
<form data-verify><input type="file" name="file"><input name="hash"><button>Check</button></form>`;

const $ = <T extends HTMLElement>(sel: string) => document.querySelector(sel) as T;
const pick = (sel: string) => {
  $<HTMLInputElement>(sel).checked = true;
  $(sel).dispatchEvent(new Event("input", { bubbles: true }));
};
const type = (sel: string, value: string) => {
  $<HTMLInputElement>(sel).value = value;
  $(sel).dispatchEvent(new Event("input", { bubbles: true }));
};

beforeEach(async () => {
  vi.resetModules();
  document.body.innerHTML = page;
  const ctx = new Proxy({}, { get: () => () => {}, set: () => true });
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(ctx as never);
  vi.spyOn(HTMLCanvasElement.prototype, "getBoundingClientRect").mockReturnValue({
    left: 0,
    top: 0,
    width: 300,
    height: 95,
  } as DOMRect);
  HTMLCanvasElement.prototype.setPointerCapture = () => {};
  HTMLCanvasElement.prototype.hasPointerCapture = () => true;
  Element.prototype.scrollIntoView = () => {};
  vi.stubGlobal("Path2D", class {});
  vi.stubGlobal(
    "ResizeObserver",
    class {
      observe() {}
    },
  );
  vi.stubGlobal("matchMedia", () => ({ addEventListener() {} }));
  await import("../src/sign/page.ts");
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const submit = (sel = "form[data-sign]") => {
  const e = new Event("submit", { cancelable: true });
  $(sel).dispatchEvent(e);
  return !e.defaultPrevented;
};
const draw = (...points: Point[]) => {
  const canvas = $("canvas");
  const at = (type: string, [x, y]: Point) => {
    const e = new MouseEvent(type, { clientX: x, clientY: y, bubbles: true });
    canvas.dispatchEvent(Object.assign(e, { pointerId: 1 }));
  };
  at("pointerdown", points[0]);
  for (const p of points.slice(1)) at("pointermove", p);
  at("pointerup", points.at(-1) as Point);
};

test("typed: name, hand and initials show in the document while one types", () => {
  expect($(".switch").hidden).toBe(false);
  expect($("[data-fill=signature] .hand.flow").textContent).toBe("Erika Muster");
  type("[name=name]", "Zoë Árpád Kiss");
  expect($("[data-fill=signature]").textContent).toBe("Zoë Árpád Kiss");
  expect($("[data-name]").textContent).toBe("Zoë Árpád Kiss");
  expect($("[data-fill=initials]").textContent).toBe("ZÁK");
  type("[name=initials]", "Z");
  type("[name=name]", "Someone Else");
  expect($("[data-fill=initials]").textContent).toBe("Z");
  pick("[value=ink]");
  expect($("[data-fill=signature] .hand.ink")).not.toBeNull();
  expect($("[data-fill=date_signed]").textContent).toMatch(/^\d{4}-\d\d-\d\d$/);
  expect(submit()).toBe(true);
  // a second click sends nothing
  expect(submit()).toBe(false);
});

test("drawn: too little is refused, undo and clear, points in units of the area", () => {
  pick("[value=drawn]");
  expect($("[data-drawn]").hidden).toBe(false);
  expect($("[data-typed]").hidden).toBe(true);
  expect(submit()).toBe(false);
  expect($("#e-strokes").textContent).toBe("Draw your whole signature.");
  draw([10, 10], [60, 40], [150, 20]);
  expect(JSON.parse($<HTMLInputElement>("[name=strokes]").value)).toEqual([
    [
      [20, 20],
      [120, 80],
      [300, 40],
    ],
  ]);
  expect($("#e-strokes").textContent).toBe("");
  expect($("[data-fill=signature] path").getAttribute("d")).toBe("M20,20Q120,80 210,60L300,40");
  draw([5, 5], [9, 9]);
  $("[data-undo]").click();
  expect(JSON.parse($<HTMLInputElement>("[name=strokes]").value)).toHaveLength(1);
  $("[data-clear]").click();
  expect($<HTMLInputElement>("[name=strokes]").value).toBe("");
  expect($<HTMLButtonElement>("[data-undo]").disabled).toBe(true);
  draw([10, 10], [60, 40], [150, 20]);
  expect(submit()).toBe(true);
});

test("verify: the hash is computed here and the file is not sent", async () => {
  const input = $<HTMLInputElement>("[type=file]");
  const form = $<HTMLFormElement>("form[data-verify]");
  const sent: string[] = [];
  form.requestSubmit = () =>
    sent.push(JSON.stringify([...new FormData(form).entries()].map(([k]) => k)));
  Object.defineProperty(input, "files", { value: [new File(["abc"], "a.pdf")] });
  input.dispatchEvent(new Event("change"));
  await vi.waitFor(() => expect(sent).toEqual(['["hash"]']));
  expect($<HTMLInputElement>("[name=hash]").value).toBe(
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  );
});
