import { afterEach, describe, expect, test, vi } from "vitest";

const domToCanvas = vi.fn();
vi.mock("modern-screenshot", () => ({ domToCanvas }));

const { captureScreenshot, encode, markRedactions, redactClone } = await import(
  "../src/feedback/screenshot.ts"
);

afterEach(() => {
  document.body.replaceChildren();
  domToCanvas.mockReset();
});

const page = () => {
  document.body.innerHTML = `
    <main>
      <p id="public">Order #12</p>
      <div id="card" data-ket-mask><span>4111 1111 1111 1111</span><img src="/card.png"></div>
      <section id="blocked" data-ket-block>private notes</section>
      <input id="name" value="Ada Lovelace">
      <input id="pw" type="password" value="hunter2" data-ket-unmask>
      <div data-ket-unmask><input id="search" value="shoes"></div>
      <textarea id="ta">draft</textarea>
      <button id="go">Pay</button>
      <p class="secret">extra</p>
      <div data-ket-feedback>widget</div>
    </main>`;
};
const marks = () =>
  Object.fromEntries(
    [...document.querySelectorAll("[data-ket-redact]")].map((e) => [
      e.id || e.className,
      (e.getAttribute("data-ket-redact") ?? "").split(" ")[0],
    ]),
  );

/** A fake canvas whose encoded size depends on the quality. */
const canvas = (sizeAt: (type: string, q: number) => number, webp = true) =>
  ({
    width: 800,
    height: 600,
    toBlob(cb: (b: Blob | null) => void, type: string, q: number) {
      const t = webp || type !== "image/webp" ? type : "image/png";
      cb(new Blob([new Uint8Array(sizeAt(t, q))], { type: t }));
    },
  }) as unknown as HTMLCanvasElement;

type Opts = { filter: (n: Node) => boolean; onCloneEachNode: (n: Node) => void; scale: number };

describe("redaction", () => {
  test("marks masked, blocked and form fields (passwords always), and undoes it", () => {
    page();
    const undo = markRedactions(document, { mask: ".secret" });
    expect(marks()).toEqual({
      card: "mask",
      blocked: "block",
      name: "mask",
      pw: "mask",
      ta: "mask",
      secret: "mask",
    });
    undo();
    expect(marks()).toEqual({});
    markRedactions(document, { maskInputs: false });
    expect(Object.keys(marks()).sort()).toEqual(["blocked", "card", "pw"]);
  });

  test("reaches into open shadow roots and contenteditable (happy-dom cannot load iframes)", () => {
    document.body.innerHTML = `<div id="host"></div><div id="ce" contenteditable>hi</div>
      <div id="tb" role="textbox">x</div><div id="off" contenteditable="false">ok</div>`;
    const sr = (document.getElementById("host") as HTMLElement).attachShadow({ mode: "open" });
    sr.innerHTML = `<input id="inner" value="ada@example.com"><span data-ket-block id="deep">x</span>`;
    markRedactions(document);
    expect(marks()).toEqual({ ce: "mask", tb: "mask" });
    expect(sr.getElementById("inner")?.getAttribute("data-ket-redact")?.split(" ")[0]).toBe("mask");
    expect(sr.getElementById("deep")?.getAttribute("data-ket-redact")?.split(" ")[0]).toBe("block");
  });

  test("a redacted clone keeps its box and loses every bit of content", () => {
    page();
    markRedactions(document);
    const clone = document.getElementById("card")?.cloneNode(true) as HTMLElement;
    redactClone(clone);
    expect(clone.childNodes).toHaveLength(0);
    expect(clone.style.getPropertyValue("color")).toBe("transparent");
    const input = document.getElementById("name")?.cloneNode(true) as HTMLInputElement;
    input.value = "Ada Lovelace";
    redactClone(input);
    expect(input.value).toBe("");
    expect(input.hasAttribute("value")).toBe(false);
    const p = document.getElementById("public")?.cloneNode(true) as HTMLElement;
    redactClone(p);
    expect(p.textContent).toBe("Order #12");
  });

  test("capture: redacted before rasterizing, the widget left out, marks removed after", async () => {
    page();
    let rasterized = "";
    domToCanvas.mockImplementation(async (node: HTMLElement, o: Opts) => {
      // what the library does: clone what the filter keeps, run the hook on every clone, then rasterize
      const walk = (n: Node): Node | null => {
        if (!o.filter(n)) return null;
        const c = n.cloneNode(false);
        for (const k of n.childNodes) {
          const kc = walk(k);
          if (kc) c.appendChild(kc);
        }
        if (n instanceof HTMLInputElement) (c as HTMLInputElement).value = n.value;
        o.onCloneEachNode(c);
        return c;
      };
      const out = walk(node) as HTMLElement;
      const values = [...out.querySelectorAll("input")].map((i) => i.value).join(",");
      rasterized = `${out.textContent} ${values} ${out.querySelectorAll("img[src]").length}`;
      return canvas(() => 1000);
    });
    const blob = await captureScreenshot();
    expect(blob.type).toBe("image/webp");
    expect(rasterized).toContain("Order #12");
    expect(rasterized).toContain("Pay");
    for (const leak of ["4111", "private notes", "Ada", "hunter2", "draft", "widget"])
      expect(rasterized).not.toContain(leak);
    expect(rasterized).toContain("shoes"); // data-ket-unmask
    expect(rasterized.endsWith(" 0")).toBe(true); // the masked card image has no src
    expect(document.querySelectorAll("[data-ket-redact]")).toHaveLength(0);
    expect((domToCanvas.mock.calls[0][1] as Opts).scale).toBeLessThanOrEqual(
      Math.max(1, 1600 / window.innerWidth),
    );
  });
});

describe("encoding", () => {
  test("WebP at the first quality under the cap", async () => {
    const qs: number[] = [];
    const b = await encode(
      canvas((_t, q) => {
        qs.push(q);
        return q > 0.7 ? 3 * 1024 * 1024 : 1024;
      }),
    );
    expect(b?.type).toBe("image/webp");
    expect(b?.size).toBe(1024);
    expect(qs).toEqual([0.9, 0.75, 0.6]);
  });

  test("JPEG where the browser cannot encode WebP", async () => {
    const b = await encode(canvas(() => 10, false));
    expect(b?.type).toBe("image/jpeg");
  });
});
