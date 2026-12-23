// The geometry of the field placer (22 §14.5): boxes in PDF points from the bottom left corner of a page, as
// `legal_envelopes.create fields` takes them, moved and resized without ever leaving the page.
import type { FieldKind, PlacedField } from "@/lib/legal";

export interface PageSize {
  w: number;
  h: number;
}
export type Box = Pick<PlacedField, "x" | "y" | "w" | "h">;

/** The smallest box the server takes. */
export const MIN = { w: 20, h: 8 };
/** The size a new box gets. */
export const SIZES: Record<FieldKind, { w: number; h: number }> = {
  signature: { w: 180, h: 44 },
  initials: { w: 60, h: 32 },
  date_signed: { w: 90, h: 18 },
  text: { w: 160, h: 18 },
};

const round = (n: number) => Math.round(n * 10) / 10;
const between = (n: number, min: number, max: number) =>
  Math.min(Math.max(n, min), Math.max(min, max));

/** `box` inside `page`: at least the smallest size, at most the page, moved in from every edge. */
export function inside(box: Box, page: PageSize): Box {
  const w = between(box.w, MIN.w, page.w);
  const h = between(box.h, MIN.h, page.h);
  return {
    w: round(w),
    h: round(h),
    x: round(between(box.x, 0, page.w - w)),
    y: round(between(box.y, 0, page.h - h)),
  };
}

/** Moved by points as the eye sees it: `dy` down the page. */
export const moved = (box: Box, dx: number, dy: number, page: PageSize): Box =>
  inside({ ...box, x: box.x + dx, y: box.y - dy }, page);

/** Resized at its lower right corner: the top left corner stays. */
export function resized(box: Box, dx: number, dy: number, page: PageSize): Box {
  const top = box.y + box.h;
  const w = between(box.w + dx, MIN.w, page.w - box.x);
  const h = between(box.h + dy, MIN.h, top);
  return { x: box.x, y: round(top - h), w: round(w), h: round(h) };
}

const STEP: Record<string, [number, number]> = {
  ArrowLeft: [-1, 0],
  ArrowRight: [1, 0],
  ArrowUp: [0, -1],
  ArrowDown: [0, 1],
};

/** What an arrow key does to a box: a point, ten with Shift; with Alt it changes the size. Null for other keys. */
export function nudged(
  box: Box,
  key: { key: string; shiftKey: boolean; altKey: boolean },
  page: PageSize,
): Box | null {
  const step = STEP[key.key];
  if (!step) return null;
  const by = key.shiftKey ? 10 : 1;
  return (key.altKey ? resized : moved)(box, step[0] * by, step[1] * by, page);
}

/** Where a box is on the drawn page, in percent of it. */
export const placed = (b: Box, page: PageSize) => ({
  left: `${(b.x / page.w) * 100}%`,
  top: `${((page.h - b.y - b.h) / page.h) * 100}%`,
  width: `${(b.w / page.w) * 100}%`,
  height: `${(b.h / page.h) * 100}%`,
});

const overlaps = (a: Box, b: Box) =>
  a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;

/**
 * A place for a new box of `kind` that covers no other one: rows from the lower third of the page down, then up, where
 * signature blocks are. A full page gets it at the first place.
 */
export function freePlace(kind: FieldKind, taken: Box[], page: PageSize): Box {
  const size = SIZES[kind];
  const left = Math.min(60, page.w * 0.1);
  const start = page.h / 3;
  const rows: number[] = [];
  for (let y = start; y >= 24; y -= 12) rows.push(y);
  for (let y = start + 12; y + size.h <= page.h - 24; y += 12) rows.push(y);
  for (const y of rows)
    for (let x = left; x + size.w <= page.w - 24; x += size.w + 12) {
      const box = inside({ x, y, ...size }, page);
      if (!taken.some((b) => overlaps(b, box))) return box;
    }
  return inside({ x: left, y: start, ...size }, page);
}

/** The signature and date of everybody who has no signature box yet, on `page` (the last one, as a rule). */
export function signatureBlocks(
  signers: string[],
  fields: PlacedField[],
  page: number,
  size: PageSize,
): PlacedField[] {
  const out = [...fields];
  for (const signer of signers) {
    if (out.some((f) => f.signer === signer && f.kind === "signature")) continue;
    for (const kind of ["signature", "date_signed"] as const) {
      const taken = out.filter((f) => f.page === page);
      out.push({ signer, kind, page, required: true, ...freePlace(kind, taken, size) });
    }
  }
  return out;
}
