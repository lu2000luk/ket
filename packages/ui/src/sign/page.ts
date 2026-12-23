// The script of the signing and verification pages (22 §14.3), served as /p/v1/sign/sign.js. Both work without it with
// typed signatures and uploads; it adds the drawing area, the signature shown in the document's boxes while one signs,
// and hashing of a file to verify in the browser. The server checks everything again.
import { busy, isBusy } from "../dsr/check.ts";
import { length, type Point, path, SIZE, toStroke } from "./ink.ts";

const $ = <T extends Element>(root: ParentNode, sel: string) => root.querySelector(sel) as T;
/** as `Ket.Legal.Signature`: the shortest signature, in units of the drawing area */
const MIN = 100;

function signing(form: HTMLFormElement) {
  const fields = form.elements;
  const input = (name: string) => fields.namedItem(name) as HTMLInputElement | null;
  const name = input("name") as HTMLInputElement;
  const initials = input("initials");
  const strokesInput = input("strokes") as HTMLInputElement;
  const typed = $<HTMLElement>(form, "[data-typed]");
  const drawn = $<HTMLElement>(form, "[data-drawn]");
  const canvas = $<HTMLCanvasElement>(form, "canvas");
  const undo = $<HTMLButtonElement>(form, "[data-undo]");
  const clear = $<HTMLButtonElement>(form, "[data-clear]");
  const error = $<HTMLElement>(form, "#e-strokes");
  const ctx = canvas.getContext("2d") as CanvasRenderingContext2D;
  let strokes: Point[][] = read(strokesInput.value);
  let live: Point[] | null = null;
  let scale = 1;

  const kind = () => (new FormData(form).get("kind") === "drawn" ? "drawn" : "typed");
  const hand = () => String(new FormData(form).get("hand") ?? "flow");

  const paint = () => {
    const box = canvas.getBoundingClientRect();
    if (!box.width) return;
    const dpr = devicePixelRatio || 1;
    const [w, h] = [Math.round(box.width * dpr), Math.round(box.height * dpr)];
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
    }
    scale = box.width / SIZE[0];
    ctx.setTransform(scale * dpr, 0, 0, scale * dpr, 0, 0);
    ctx.clearRect(0, 0, SIZE[0], SIZE[1] + 1);
    ctx.lineCap = ctx.lineJoin = "round";
    ctx.lineWidth = 3;
    ctx.strokeStyle = getComputedStyle(canvas).color;
    ctx.stroke(new Path2D(path(live ? [...strokes, live] : strokes)));
  };

  const changed = () => {
    strokesInput.value = strokes.length ? JSON.stringify(strokes) : "";
    undo.disabled = clear.disabled = !strokes.length;
    if (strokes.length) error.textContent = "";
    paint();
    preview();
  };

  /** the boxes of this signer in the text of the document */
  const preview = () => {
    for (const box of document.querySelectorAll<HTMLElement>("[data-fill]")) {
      const to = $<HTMLElement>(box, "i");
      const what = box.dataset.fill;
      if (what === "date_signed") {
        // the server's day is the one that counts, and it is UTC there too
        to.textContent = new Date().toISOString().slice(0, 10);
      } else if (what === "signature" && kind() === "drawn") {
        to.replaceChildren(...(strokes.length ? [svg(strokes)] : []));
      } else {
        const text = what === "initials" ? (initials?.value ?? "") : name.value;
        const old = to.querySelector<HTMLElement>(".hand");
        if (old?.classList.contains(hand())) old.textContent = text;
        else
          to.replaceChildren(
            Object.assign(document.createElement("span"), {
              className: `hand ${hand()}`,
              textContent: text,
            }),
          );
      }
    }
  };

  const show = () => {
    const draw = kind() === "drawn";
    typed.hidden = draw;
    drawn.hidden = !draw;
    paint();
    preview();
  };

  const point = (e: PointerEvent): Point => {
    const box = canvas.getBoundingClientRect();
    return [(e.clientX - box.left) / scale, (e.clientY - box.top) / scale];
  };
  canvas.addEventListener("pointerdown", (e) => {
    if (e.button || live) return;
    canvas.setPointerCapture(e.pointerId);
    canvas.classList.add("on");
    live = [point(e)];
    paint();
  });
  canvas.addEventListener("pointermove", (e) => {
    if (!live || !canvas.hasPointerCapture(e.pointerId)) return;
    const all = e.getCoalescedEvents?.() ?? [];
    live.push(...(all.length ? all : [e]).map(point));
    paint();
  });
  const end = () => {
    if (!live) return;
    strokes = [...strokes, toStroke(live)];
    live = null;
    canvas.classList.remove("on");
    changed();
  };
  canvas.addEventListener("pointerup", end);
  canvas.addEventListener("pointercancel", end);
  undo.addEventListener("click", () => {
    strokes = strokes.slice(0, -1);
    changed();
  });
  clear.addEventListener("click", () => {
    strokes = [];
    changed();
  });
  canvas.addEventListener("keydown", (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key === "z" && strokes.length) {
      e.preventDefault();
      undo.click();
    }
  });

  let own = !initials || initials.value !== short(name.value);
  initials?.addEventListener("input", () => {
    own = true;
  });
  form.addEventListener("input", (e) => {
    if (e.target === name) {
      if (initials && !own) initials.value = short(name.value);
      for (const el of form.querySelectorAll("[data-name]")) el.textContent = name.value;
    }
    if ((e.target as HTMLInputElement).name === "kind") show();
    else preview();
  });
  // in the capture phase: before the form is marked as sent
  form.addEventListener(
    "submit",
    (e) => {
      if (kind() !== "drawn" || strokes.reduce((s, p) => s + length(p), 0) >= MIN) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      error.textContent = form.dataset.drawError ?? "";
      canvas.scrollIntoView({ block: "center" });
      canvas.focus({ preventScroll: true });
    },
    true,
  );

  new ResizeObserver(paint).observe(canvas);
  matchMedia("(prefers-color-scheme:dark)").addEventListener("change", paint);
  $<HTMLElement>(form, ".switch").hidden = false;
  show();
  changed();
}

const short = (name: string) =>
  name
    .trim()
    .split(/\s+/)
    .slice(0, 4)
    .map((w) => [...w][0] ?? "")
    .join("")
    .toUpperCase();

/** what a rejected form sent, drawn again */
function read(json: string): Point[][] {
  try {
    const v = JSON.parse(json || "[]");
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

function svg(strokes: Point[][]): SVGElement {
  const ns = "http://www.w3.org/2000/svg";
  const all = strokes.flat();
  const [xs, ys] = [all.map((p) => p[0]), all.map((p) => p[1])];
  const [x, y] = [Math.min(...xs) - 3, Math.min(...ys) - 3];
  const el = document.createElementNS(ns, "svg");
  el.setAttribute("viewBox", `${x} ${y} ${Math.max(...xs) - x + 3} ${Math.max(...ys) - y + 3}`);
  el.setAttribute("preserveAspectRatio", "xMinYMax");
  const p = document.createElementNS(ns, "path");
  p.setAttribute("d", path(strokes));
  for (const [k, v] of Object.entries({
    fill: "none",
    stroke: "currentColor",
    "stroke-width": "4",
    "stroke-linecap": "round",
    "stroke-linejoin": "round",
  }))
    p.setAttribute(k, v);
  el.append(p);
  return el;
}

/** The chosen file never leaves the browser: its hash is sent instead. Without a secure context the file is. */
function verifying(form: HTMLFormElement) {
  const file = $<HTMLInputElement>(form, "input[type=file]");
  const hash = $<HTMLInputElement>(form, "[name=hash]");
  if (!globalThis.crypto?.subtle) return;
  file.addEventListener("change", async () => {
    const f = file.files?.[0];
    if (!f) return;
    hash.value = "";
    const sum = new Uint8Array(await crypto.subtle.digest("SHA-256", await f.arrayBuffer()));
    if (file.files?.[0] !== f) return;
    hash.value = Array.from(sum, (b) => b.toString(16).padStart(2, "0")).join("");
    file.disabled = true;
    form.requestSubmit();
    file.disabled = false;
  });
}

for (const form of document.forms) {
  if (form.dataset.sign !== undefined) signing(form);
  if (form.dataset.verify !== undefined) verifying(form);
  form.addEventListener("submit", (e) => {
    if (isBusy(form)) e.preventDefault();
    else busy(form, true);
  });
}
// back from the browser's cache: the buttons work again
addEventListener("pageshow", (e) => {
  if (e.persisted) for (const form of document.forms) busy(form, false);
});
