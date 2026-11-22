// Screenshot annotation (06 §3.1, v1): draw, arrow and blur box over the redacted capture, then re-encoded.
// A blur box pixelates its area in big blocks, so text under it cannot be read back.
import type { Strings } from "./i18n.ts";
import { encode } from "./screenshot.ts";

export type Tool = "draw" | "arrow" | "blur";
type Pt = [number, number];
export interface Shape {
  tool: Tool;
  /** draw: the stroke; arrow and blur: start and end. */
  points: Pt[];
}

const RED = "#dc2626";

/** The rectangle two corners span, clamped to `w`×`h`; null when empty. */
export function rectOf(
  a: Pt,
  b: Pt,
  w: number,
  h: number,
): [number, number, number, number] | null {
  const x0 = Math.max(0, Math.min(a[0], b[0]));
  const y0 = Math.max(0, Math.min(a[1], b[1]));
  const x1 = Math.min(w, Math.max(a[0], b[0]));
  const y1 = Math.min(h, Math.max(a[1], b[1]));
  return x1 - x0 >= 1 && y1 - y0 >= 1
    ? [Math.floor(x0), Math.floor(y0), Math.ceil(x1 - x0), Math.ceil(y1 - y0)]
    : null;
}

/** Replaces every `block`×`block` cell of the `w`×`h` RGBA pixels with its average colour, in place. */
export function pixelate(px: Uint8ClampedArray, w: number, h: number, block: number): void {
  for (let by = 0; by < h; by += block)
    for (let bx = 0; bx < w; bx += block) {
      const sum = [0, 0, 0, 0];
      let n = 0;
      const ey = Math.min(h, by + block);
      const ex = Math.min(w, bx + block);
      for (let y = by; y < ey; y++)
        for (let x = bx; x < ex; x++) {
          const i = (y * w + x) * 4;
          for (let c = 0; c < 4; c++) sum[c] += px[i + c];
          n++;
        }
      for (let y = by; y < ey; y++)
        for (let x = bx; x < ex; x++) {
          const i = (y * w + x) * 4;
          for (let c = 0; c < 4; c++) px[i + c] = Math.round(sum[c] / n);
        }
    }
}

/** The two barb ends of an arrow from `a` to `b`. */
export function arrowHead(a: Pt, b: Pt, len: number): [Pt, Pt] {
  const t = Math.atan2(b[1] - a[1], b[0] - a[0]);
  const at = (d: number): Pt => [b[0] - len * Math.cos(t + d), b[1] - len * Math.sin(t + d)];
  return [at(Math.PI / 7), at(-Math.PI / 7)];
}

/** Draws `base` and the shapes in order (a blur box blurs what is under it, earlier marks included). */
export function paint(ctx: CanvasRenderingContext2D, base: CanvasImageSource, shapes: Shape[]) {
  const { width: w, height: h } = ctx.canvas;
  ctx.drawImage(base, 0, 0, w, h);
  const line = Math.max(3, Math.round(w / 300));
  ctx.lineWidth = line;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";
  ctx.strokeStyle = RED;
  for (const s of shapes) {
    const p = s.points;
    if (s.tool === "blur") {
      const r = rectOf(p[0], p[p.length - 1], w, h);
      if (!r) continue;
      const img = ctx.getImageData(...r);
      pixelate(img.data, r[2], r[3], Math.max(12, Math.round(w / 80)));
      ctx.putImageData(img, r[0], r[1]);
      continue;
    }
    ctx.beginPath();
    ctx.moveTo(...p[0]);
    if (s.tool === "draw") for (const q of p.slice(1)) ctx.lineTo(...q);
    else {
      const end = p[p.length - 1];
      ctx.lineTo(...end);
      const [l, r] = arrowHead(p[0], end, line * 5);
      ctx.moveTo(...l);
      ctx.lineTo(...end);
      ctx.lineTo(...r);
    }
    ctx.stroke();
  }
}

const loadImage = async (blob: Blob): Promise<HTMLImageElement> => {
  const img = new Image();
  const url = URL.createObjectURL(blob);
  try {
    img.src = url;
    await img.decode();
    return img;
  } finally {
    URL.revokeObjectURL(url);
  }
};

export interface Annotator {
  /** The marked-up image, or null when cancelled. */
  readonly result: Promise<Blob | null>;
  cancel(): void;
}

/**
 * Opens the editor in `parent` over `blob`. Tools are buttons (`aria-pressed`); marks are made with a pointer.
 */
export function annotate(parent: HTMLElement, blob: Blob, s: Strings): Annotator {
  let finish: (b: Blob | null) => void = () => {};
  const result = new Promise<Blob | null>((r) => {
    finish = r;
  });
  const root = document.createElement("div");
  root.className = "annot";
  root.setAttribute("role", "group");
  root.setAttribute("aria-label", s.markup);
  const bar = document.createElement("div");
  bar.className = "tools";
  const canvas = document.createElement("canvas");
  canvas.setAttribute("aria-label", s.markup);
  const btn = (label: string, on: () => void, cls = "") => {
    const b = document.createElement("button");
    b.type = "button";
    b.textContent = label;
    if (cls) b.className = cls;
    b.addEventListener("click", on);
    bar.append(b);
    return b;
  };
  let tool: Tool = "draw";
  const tools: [Tool, HTMLButtonElement][] = (["draw", "arrow", "blur"] as Tool[]).map((t) => [
    t,
    btn(s[t], () => pick(t)),
  ]);
  const pick = (t: Tool) => {
    tool = t;
    for (const [k, b] of tools) b.setAttribute("aria-pressed", String(k === t));
  };
  pick("draw");
  const shapes: Shape[] = [];
  let img: HTMLImageElement | undefined;
  const redraw = () => {
    const ctx = canvas.getContext("2d");
    if (img && ctx) paint(ctx, img, shapes);
  };
  btn(s.undo, () => {
    shapes.pop();
    redraw();
  });
  let done = false;
  const end = (b: Blob | null) => {
    if (done) return;
    done = true;
    root.remove();
    finish(b);
  };
  btn(s.cancel, () => end(null));
  const failed = document.createElement("p");
  failed.setAttribute("role", "alert");
  const fail = () => {
    failed.textContent = s.shotFailed;
  };
  // Never fall back to the un-annotated blob: it would send what the user blurred out.
  btn(
    s.done,
    () =>
      void (shapes.length ? encode(canvas) : Promise.resolve(blob)).then(
        (b) => (b ? end(b) : fail()),
        fail,
      ),
    "primary",
  );
  root.append(bar, failed, canvas);
  parent.append(root);
  // Marks need a pointer; the tools, Undo, Cancel and Done work from the keyboard.
  tools[0][1].focus();

  const at = (e: PointerEvent): Pt => {
    const r = canvas.getBoundingClientRect();
    return [
      ((e.clientX - r.left) * canvas.width) / (r.width || 1),
      ((e.clientY - r.top) * canvas.height) / (r.height || 1),
    ];
  };
  let cur: Shape | undefined;
  canvas.addEventListener("pointerdown", (e) => {
    canvas.setPointerCapture?.(e.pointerId);
    cur = { tool, points: [at(e), at(e)] };
    shapes.push(cur);
  });
  canvas.addEventListener("pointermove", (e) => {
    if (!cur) return;
    if (cur.tool === "draw") cur.points.push(at(e));
    else cur.points[1] = at(e);
    redraw();
  });
  const up = () => {
    cur = undefined;
  };
  canvas.addEventListener("pointerup", up);
  canvas.addEventListener("pointercancel", up);

  void loadImage(blob).then(
    (i) => {
      img = i;
      canvas.width = i.naturalWidth;
      canvas.height = i.naturalHeight;
      redraw();
    },
    () => end(blob),
  );
  return { result, cancel: () => end(null) };
}
