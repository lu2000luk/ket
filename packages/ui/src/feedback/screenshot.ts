// DOM screenshots for feedback (06 §3.1). C-S5 was not run (Milestone E ruling): the plan's first choice,
// `modern-screenshot` (MIT), loaded only when the user asks for a screenshot.
//
// Redaction happens before rasterizing: the live elements to hide are marked, and each clone of a marked element
// loses its content (children, value, src, …) and keeps only its box, filled. Masked by default: `[data-ket-mask]`,
// `[data-ket-block]`, every form field (`maskInputs: false` keeps only passwords masked; `data-ket-unmask` opts a
// field out, never a password). The widget itself (`[data-ket-feedback]`) and custom UIs (`[data-ket-ui]`) are left out.

/** Elements whose content is replaced by a grey box. */
export const MASK = "[data-ket-mask]";
/** Elements replaced by a dark box. */
export const BLOCK = "[data-ket-block]";
const FIELDS =
  "input:not([type=button]):not([type=submit]):not([type=reset]):not([type=image]), textarea, select, " +
  "[contenteditable]:not([contenteditable=false]), [role=textbox]";
const PASSWORD = "input[type=password]";
const ATTR = "data-ket-redact";
export const MAX_WIDTH = 1600;
export const MAX_BYTES = 2 * 1024 * 1024;

export interface ScreenshotOptions {
  /** More elements to mask (a CSS selector). */
  mask?: string;
  /** Mask every form field (default true). */
  maskInputs?: boolean;
  /** Default 1600 px. */
  maxWidth?: number;
  /** Default 2 MiB. */
  maxBytes?: number;
}

/** `root.querySelectorAll(sel)` that also descends into open shadow roots and same-origin iframes (both get cloned). */
function queryAll(root: ParentNode, sel: string): Element[] {
  const out = [...root.querySelectorAll(sel)];
  for (const el of root.querySelectorAll("*")) {
    if (el.shadowRoot) out.push(...queryAll(el.shadowRoot, sel));
    if (el.tagName === "IFRAME") {
      let d: Document | null = null;
      try {
        d = (el as HTMLIFrameElement).contentDocument;
      } catch {
        // cross-origin: not cloned either
      }
      if (d) out.push(...queryAll(d, sel));
    }
  }
  return out;
}

/** Marks the elements of `root` to redact (`data-ket-redact="mask|block W H"`); returns the undo. */
export function markRedactions(root: ParentNode, o: ScreenshotOptions = {}): () => void {
  const marked: Element[] = [];
  const mark = (el: Element, how: "mask" | "block") => {
    if (el.hasAttribute(ATTR)) return;
    const r = el.getBoundingClientRect();
    el.setAttribute(ATTR, `${how} ${Math.ceil(r.width)} ${Math.ceil(r.height)}`);
    marked.push(el);
  };
  for (const el of queryAll(root, BLOCK)) mark(el, "block");
  for (const el of queryAll(root, o.mask ? `${MASK},${o.mask}` : MASK)) mark(el, "mask");
  for (const el of queryAll(root, o.maskInputs === false ? PASSWORD : FIELDS))
    if (el.matches(PASSWORD) || !el.closest("[data-ket-unmask]")) mark(el, "mask");
  return () => {
    for (const el of marked) el.removeAttribute(ATTR);
  };
}

const STRIP = [
  "value",
  "placeholder",
  "src",
  "srcset",
  "href",
  "title",
  "alt",
  "poster",
  "content",
];

/** Runs on every cloned node before it is rasterized: a marked element keeps its box, never its content. */
export function redactClone(node: Node): void {
  if (node.nodeType !== 1) return;
  const el = node as HTMLElement;
  const v = el.getAttribute(ATTR);
  if (!v) return;
  const [how, w, h] = v.split(" ");
  el.replaceChildren();
  for (const a of STRIP) el.removeAttribute(a);
  if ("value" in el) (el as HTMLInputElement).value = "";
  const s = el.style;
  const set = (k: string, val: string) => s?.setProperty(k, val, "important");
  set("width", `${w}px`);
  set("height", `${h}px`);
  set("box-sizing", "border-box");
  set("background", how === "block" ? "#1f2937" : "#9ca3af");
  set("color", "transparent");
  set("border-color", "transparent");
}

// the widget, and a custom UI of the UI Kit (`<ket-ui data-ket-ui>` or its iframe), e.g. a custom feedback widget
const isWidget = (n: Node) =>
  n.nodeType === 1 &&
  ((n as Element).hasAttribute("data-ket-feedback") || (n as Element).hasAttribute("data-ket-ui"));

/** One encode, as WebP when the browser can (else JPEG; the server takes PNG, JPEG and WebP). */
export const toBlob = (c: HTMLCanvasElement, type: string, q: number) =>
  new Promise<Blob | null>((res) => c.toBlob(res, type, q));

/**
 * Encodes `canvas` at most `maxBytes`: lower qualities first, then half the size; null when nothing fits.
 */
export async function encode(
  canvas: HTMLCanvasElement,
  maxBytes = MAX_BYTES,
): Promise<Blob | null> {
  let c = canvas;
  for (let pass = 0; pass < 3; pass++) {
    for (const q of [0.9, 0.75, 0.6, 0.45]) {
      let b = await toBlob(c, "image/webp", q);
      if (b && b.type !== "image/webp") b = await toBlob(c, "image/jpeg", q);
      if (b && b.size <= maxBytes) return b;
    }
    c = resize(c, Math.floor(c.width / 2));
  }
  return null;
}

/** `c` scaled down to `width` (aspect kept); `c` itself when it is not wider. */
export function resize(c: HTMLCanvasElement, width: number): HTMLCanvasElement {
  if (c.width <= width) return c;
  const out = document.createElement("canvas");
  out.width = width;
  out.height = Math.max(1, Math.round((c.height * width) / c.width));
  out.getContext("2d")?.drawImage(c, 0, 0, out.width, out.height);
  return out;
}

/**
 * The visible viewport as a canvas, redacted, at most `maxWidth` px wide. The widget is left out.
 */
export async function captureCanvas(o: ScreenshotOptions = {}): Promise<HTMLCanvasElement> {
  const { domToCanvas } = await import("modern-screenshot");
  const maxWidth = o.maxWidth ?? MAX_WIDTH;
  const w = window.innerWidth;
  const h = window.innerHeight;
  const undo = markRedactions(document, o);
  try {
    const canvas = await domToCanvas(document.documentElement, {
      width: w,
      height: h,
      scale: Math.min(window.devicePixelRatio || 1, maxWidth / w),
      style: { transform: `translate(${-window.scrollX}px, ${-window.scrollY}px)` },
      filter: (n) => !isWidget(n),
      onCloneEachNode: redactClone,
      timeout: 10_000,
    });
    return resize(canvas, maxWidth);
  } finally {
    undo();
  }
}

/** The redacted viewport, encoded (WebP ≤ 1600 px wide, ≤ 2 MiB by default). Throws when it cannot be taken. */
export async function captureScreenshot(o: ScreenshotOptions = {}): Promise<Blob> {
  const blob = await encode(await captureCanvas(o), o.maxBytes);
  if (!blob) throw new Error("screenshot over the size limit");
  return blob;
}

/**
 * One element as a PNG, exactly as it is on screen (the dashboard's "as shown" chart export and Copy image): canvases
 * included, nothing redacted (the member already sees it), `[data-export-skip]` children left out, at
 * `scale` × devicePixelRatio.
 */
export async function captureElement(
  el: HTMLElement,
  o: { scale?: number; backgroundColor?: string } = {},
): Promise<Blob> {
  const { domToBlob } = await import("modern-screenshot");
  return domToBlob(el, {
    type: "image/png",
    backgroundColor: o.backgroundColor,
    scale: (o.scale ?? 1) * (window.devicePixelRatio || 1),
    filter: (n) => !(n instanceof Element && n.hasAttribute("data-export-skip")),
    timeout: 10_000,
  });
}
