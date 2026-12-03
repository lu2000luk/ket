// Insight exports from the dashboard (15 §6.2, §6.10): the remembered options (`ket:export`), the `insights.export`
// input they make, and the runs: CSV sync, XLSX and PDF async (a toast follows the `exr_` row until its Download),
// PNG "as shown" on the client (`@ket/ui` captureElement, no Op, no audit row) or rendered on the server.
import { toastManager } from "@/components/ui/toast";
import { type Api, ApiError } from "@/lib/api";
import { t } from "@/lib/i18n";
import { activeSlot, getTriple } from "@/lib/theme";
import { errorMessage } from "@/lib/toast";

export type ExportFormat = "csv" | "xlsx" | "png" | "pdf";
// shortcut: PDF is left out while the server answers `unavailable` for it (#287); add it back with the render step.
export const FORMATS: ExportFormat[] = ["csv", "xlsx", "png"];

export type ExportSource =
  | { insight_id: string }
  | { ast: Record<string, unknown> }
  | { sql: Record<string, unknown> };

/** What an export menu exports: the insight as it is on screen. */
export interface ExportTarget {
  envId: string;
  source: ExportSource;
  title: string;
  viz?: unknown;
  variables?: Record<string, unknown>;
  /** a SQL insight's `{param}` values */
  params?: Record<string, unknown>;
  segment?: string;
  /** the chart element on screen, for "as shown" PNGs and Copy image (null when no chart is drawn) */
  chart?: () => HTMLElement | null;
}

/** An Op input without its `env_id`: an `insights.query` input is an export's `ast`, a `sql.query` one its `sql`. */
export function withoutEnv(input: Record<string, unknown>): Record<string, unknown> {
  const { env_id: _env, ...rest } = input;
  return rest;
}

export const SIZES = {
  shown: null,
  slide: [1920, 1080],
  document: [1200, 675],
  square: [1080, 1080],
  custom: null,
} as const;
export type SizePreset = keyof typeof SIZES;

export interface ExportPrefs {
  format: ExportFormat;
  theme: "current" | "light" | "dark";
  scale: 1 | 2 | 3;
  size: SizePreset;
  width: number;
  height: number;
  table: boolean;
  chart: boolean;
  metadata: boolean;
  shape: "wide" | "long";
  paper: "a4" | "letter";
  orientation: "portrait" | "landscape";
}

const KEY = "ket:export";
const LETTER = /-(US|CA|MX|PH|CL|CO|VE)$/i;

export function defaultPrefs(lang = globalThis.navigator?.language ?? "en-US"): ExportPrefs {
  return {
    format: "csv",
    theme: "current",
    scale: 2,
    size: "shown",
    width: 960,
    height: 540,
    table: true,
    chart: true,
    metadata: true,
    shape: "wide",
    paper: LETTER.test(lang) ? "letter" : "a4",
    orientation: "landscape",
  };
}

export function loadPrefs(): ExportPrefs {
  const d = defaultPrefs();
  try {
    const v = JSON.parse(localStorage.getItem(KEY) ?? "null") as Partial<ExportPrefs> | null;
    if (!v || typeof v !== "object") return d;
    const p = { ...d, ...v };
    return FORMATS.includes(p.format) ? p : { ...p, format: d.format };
  } catch {
    return d;
  }
}

export function savePrefs(p: ExportPrefs) {
  try {
    localStorage.setItem(KEY, JSON.stringify(p));
  } catch {
    // private window: the dialog just forgets
  }
}

const clamp = (n: number) => Math.min(4096, Math.max(16, Math.round(n) || 16));

/** The chart size in CSS px: the preset, the custom size, or the chart as drawn (960 × 540 without one). */
export function sizeOf(p: ExportPrefs, el?: HTMLElement | null): [number, number] {
  const preset = SIZES[p.size];
  if (preset) return [preset[0], preset[1]];
  if (p.size === "custom") return [clamp(p.width), clamp(p.height)];
  return el?.clientWidth ? [clamp(el.clientWidth), clamp(el.clientHeight)] : [960, 540];
}

/** Browsers refuse bigger canvases (Safari: 16 777 216 px), so a PNG is at most this many pixels. */
export const MAX_PIXELS = 16_777_216;

/** `scale` lowered so a `w` × `h` chart stays within MAX_PIXELS. */
export const fitScale = (w: number, h: number, scale: number) =>
  Math.min(scale, Math.sqrt(MAX_PIXELS / (w * h)));

/** The PNG is taken from the screen when it would look the same: current theme, size as shown, a chart drawn. */
export const fromScreen = (target: ExportTarget, p: ExportPrefs) =>
  p.theme === "current" && p.size === "shown" && !!target.chart?.();

/** The `insights.export` input for a format. */
export function exportInput(
  target: ExportTarget,
  p: ExportPrefs,
  format: ExportFormat | "svg",
  extra: Record<string, unknown> = {},
): Record<string, unknown> {
  const visual = format === "png" || format === "pdf" || format === "svg";
  const [width, height] = sizeOf(p, target.chart?.());
  return {
    env_id: target.envId,
    ...target.source,
    format,
    title: target.title.slice(0, 200),
    ...(target.viz && Object.keys(target.viz).length ? { viz: target.viz } : {}),
    ...(target.variables ? { variables: target.variables } : {}),
    ...(target.params ? { params: target.params } : {}),
    ...(target.segment ? { segment: target.segment } : {}),
    ...(format === "csv" || format === "xlsx" ? { shape: p.shape } : {}),
    ...(format === "xlsx" || format === "pdf"
      ? { include: { table: p.table, chart: p.chart, metadata: p.metadata } }
      : {}),
    ...(visual
      ? {
          theme: p.theme === "current" ? getTriple(activeSlot()) : p.theme,
          width,
          height,
          ...(format === "png" ? { scale: p.scale } : {}),
        }
      : {}),
    ...(format === "pdf" ? { paper: p.paper, orientation: p.orientation } : {}),
    timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    locale: globalThis.navigator?.language ?? "en",
    ...extra,
  };
}

interface Done {
  status: "done" | "running";
  export_id: string;
  name: string;
  url?: string;
  content_base64?: string;
}

export const fileName = (title: string, ext: string) =>
  `${title.replace(/[\\/:*?"<>|\s]+/g, "_").slice(0, 120) || "export"}.${ext}`;

function save(href: string, name: string) {
  const a = document.createElement("a");
  a.href = href;
  a.download = name;
  a.rel = "noopener";
  a.click();
}

export function saveBlob(blob: Blob, name: string) {
  const url = URL.createObjectURL(blob);
  save(url, name);
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
}

const bytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));

/** The nearest painted background behind `el`, so a transparent chart gets its panel's surface. */
function backgroundOf(el: HTMLElement): string | undefined {
  for (let n: HTMLElement | null = el; n; n = n.parentElement) {
    const c = getComputedStyle(n).backgroundColor;
    if (c && c !== "transparent" && !/rgba\(.*,\s*0\)$/.test(c)) return c;
  }
  return undefined;
}

async function screenPng(el: HTMLElement, scale: number): Promise<Blob> {
  const { captureElement } = await import("@ket/ui/feedback");
  // captureElement multiplies by devicePixelRatio: fit the product, then hand back its share
  const dpr = window.devicePixelRatio || 1;
  const fit = fitScale(el.clientWidth || 1, el.clientHeight || 1, scale * dpr) / dpr;
  return captureElement(el, { scale: fit, backgroundColor: backgroundOf(el) });
}

async function svgToPng(svg: Uint8Array, w: number, h: number, scale: number): Promise<Blob> {
  const url = URL.createObjectURL(new Blob([svg as BlobPart], { type: "image/svg+xml" }));
  try {
    const img = new Image();
    img.src = url;
    await img.decode();
    const c = document.createElement("canvas");
    const s = fitScale(w, h, scale);
    c.width = Math.floor(w * s);
    c.height = Math.floor(h * s);
    c.getContext("2d")?.drawImage(img, 0, 0, c.width, c.height);
    return await new Promise<Blob>((res, rej) =>
      c.toBlob((b) => (b ? res(b) : rej(new Error("png"))), "image/png"),
    );
  } finally {
    URL.revokeObjectURL(url);
  }
}

/** The chart as a PNG: from the screen when it looks the same, else the server's render (its SVG rasterized
 * here while the server has no PNG step). */
export async function pngOf(api: Api, target: ExportTarget, p: ExportPrefs): Promise<Blob> {
  const el = target.chart?.();
  if (el && fromScreen(target, p)) return screenPng(el, p.scale);
  try {
    const r = await api.op<Done>(
      "insights.export",
      exportInput(target, p, "png", { inline: true }),
    );
    return new Blob([bytes(r.content_base64 ?? "") as BlobPart], { type: "image/png" });
  } catch (e) {
    if (!(e instanceof ApiError) || e.code !== "unavailable") throw e;
    const r = await api.op<Done>(
      "insights.export",
      exportInput(target, p, "svg", { inline: true }),
    );
    const [w, h] = sizeOf(p, el);
    return svgToPng(bytes(r.content_base64 ?? ""), w, h, p.scale);
  }
}

/** A loading toast for work that takes longer than a moment (a sync export downloads at once otherwise). */
async function withToast<T>(name: string, work: Promise<T>): Promise<T> {
  let id: string | null = null;
  const h = setTimeout(() => {
    id = toastManager.add({ type: "loading", title: t("export.running", { name }), timeout: 0 });
  }, 800);
  try {
    return await work;
  } finally {
    clearTimeout(h);
    if (id) toastManager.close(id);
  }
}

export const POLL_MS = 1500;
/** How long a toast follows an export; after that the run is only on `/exports`. */
export const FOLLOW_MS = 10 * 60_000;

interface Adhoc {
  status: string;
  error?: string | null;
}

/** Follows an async export with one toast: progress, then Download (or the error). Listed on `/exports` too. */
export async function follow(api: Api, envId: string, id: string, name: string) {
  const toastId = toastManager.add({
    type: "loading",
    title: t("export.running", { name }),
    timeout: 0,
  });
  try {
    for (const end = Date.now() + FOLLOW_MS; ; ) {
      const x = await api.op<Adhoc>("exports.get_adhoc", { env_id: envId, id });
      if (x.status === "succeeded") break;
      if (x.status === "failed" || x.status === "cancelled")
        throw new Error(x.error || t("export.failed"));
      if (Date.now() >= end) {
        toastManager.update(toastId, {
          type: "info",
          title: t("export.still_running", { name }),
          timeout: 8000,
        });
        return;
      }
      await new Promise((r) => setTimeout(r, POLL_MS));
    }
    toastManager.update(toastId, {
      type: "success",
      title: t("export.ready", { name }),
      timeout: 15_000,
      actionProps: {
        children: t("export.download"),
        onClick: () => {
          toastManager.close(toastId);
          void download(api, envId, id, name);
        },
      },
    });
  } catch (e) {
    toastManager.update(toastId, {
      type: "error",
      title: t("export.failed"),
      description: errorMessage(e),
      timeout: 8000,
    });
  }
}

async function download(api: Api, envId: string, id: string, name: string) {
  try {
    const r = await api.op<{ url?: string }>("exports.download", { env_id: envId, id });
    if (r.url) save(r.url, name);
  } catch (e) {
    toastManager.add({ type: "error", title: t("export.failed"), description: errorMessage(e) });
  }
}

/** Runs one export: PNG as a blob, CSV as a sync link, XLSX and PDF in the background. Throws on failure. */
export async function runExport(
  api: Api,
  target: ExportTarget,
  p: ExportPrefs,
  format: ExportFormat,
) {
  if (format === "png") {
    saveBlob(await withToast(target.title, pngOf(api, target, p)), fileName(target.title, "png"));
    return;
  }
  const async = format !== "csv";
  const r = await withToast(
    target.title,
    api.op<Done>("insights.export", exportInput(target, p, format, async ? { async } : {})),
  );
  if (r.status === "running") void follow(api, target.envId, r.export_id, r.name);
  else if (r.url) save(r.url, r.name);
}

/** Copy image: the PNG on the clipboard (the promise goes in, so Safari keeps the user gesture). */
export function canCopyImage(): boolean {
  return typeof ClipboardItem !== "undefined" && !!globalThis.navigator?.clipboard?.write;
}

export async function copyImage(api: Api, target: ExportTarget, p: ExportPrefs) {
  await navigator.clipboard.write([new ClipboardItem({ "image/png": pngOf(api, target, p) })]);
}
