// The signing step of `legal-pdf` (plan 22 §14.3, §14.5): the signatures, initials, dates and texts of an envelope
// drawn into its PDF, with the certificate of completion as last pages. Everything is appended as one incremental
// update: the bytes the signers read stay the first bytes of the signed file, so their hash can still be checked in
// it. With `seal` the update leaves room for a detached signature over the whole file (PAdES B-B, ETSI EN 319 142-1).
import { type FontFile, type LegalInput, layout } from "./legal.ts";
import { concat, FontUse, latin1, num, Objects, ref, str } from "./pdf.ts";
import {
  type Dict,
  Name,
  type Obj,
  type PageInfo,
  Pdf,
  Ref,
  Str,
  serialize,
  UnreadablePdf,
} from "./read.ts";
import { parseTtf } from "./ttf.ts";

/** What goes into a field box: a box on a 1-based page, in points from the bottom left of the page as it is seen. */
export interface Stamp extends Mark {
  page: number;
  x: number;
  y: number;
  w: number;
  h: number;
  kind: "signature" | "initials" | "date_signed" | "text";
  /** a small line below a signature: who and when */
  note?: string;
}

export interface Mark {
  /** a typed signature, a date, a text */
  text?: string;
  /** the hand of a typed signature: 0, 1 or 2 */
  hand?: number;
  /** a drawn signature: strokes of points in any unit, y down */
  strokes?: [number, number][][];
}

export interface StampInput {
  stamps: Stamp[];
  /** the certificate of completion, appended after the last page */
  certificate: LegalInput;
  /** the signatures shown in the certificate, by the role of its signature fields (a signer id) */
  marks?: Record<string, Mark>;
  /** 32 hex characters, the id of this version of the file */
  id: string;
  seal?: {
    name: string;
    reason: string /** `D:YYYYMMDDHHmmSSZ` */;
    at: string /** bytes */;
    size: number;
  };
}

export interface StampOutput {
  /** what to append to the file */
  update: Uint8Array;
  /** characters no font has, drawn as `?` */
  missing: string[];
  /** where the hex digits of the seal go in the whole file */
  contents?: { at: number; length: number };
}

export interface PdfInfo {
  /** width and height of every page as it is seen */
  pages: { w: number; h: number }[];
  missing: string[];
}

const INK = "0.07 0.12 0.35";
const TEXT = "0.1 0.1 0.12";
const NOTE = "0.42 0.43 0.46";
const RANGE = "0000000000";

const seen = (p: PageInfo) =>
  p.rotate % 180 ? { w: p.box[3], h: p.box[2] } : { w: p.box[2], h: p.box[3] };

/** The page sizes of an uploaded PDF (none without one), and the characters of `text` no font can draw. */
export async function pdfInfo(
  pdf: Uint8Array | null,
  text: string,
  files: FontFile[],
): Promise<PdfInfo> {
  const src = pdf && (await Pdf.open(pdf));
  // a file that cannot be stamped later is refused now
  if (src) (await src.pages()).forEach(upright);
  const pages = src ? (await src.pages()).map(seen) : [];
  const fonts = files.map((f) => parseTtf(f.data, f.name));
  const missing = [...new Set(text)].filter(
    (ch) => ch.trim() && !fonts.some((f) => f.glyph(ch.codePointAt(0) as number)),
  );
  return { pages, missing };
}

/** User space from the page as it is seen, whatever its rotation and crop box. */
export function upright({ box: [x, y, w, h], rotate }: PageInfo): string {
  const m = {
    0: [1, 0, 0, 1, x, y],
    90: [0, 1, -1, 0, x + w, y],
    180: [-1, 0, 0, -1, x + w, y + h],
    270: [0, -1, 1, 0, x, y + h],
  }[rotate];
  if (!m) throw new UnreadablePdf("one of its pages is turned by an odd angle");
  return `${m.map(num).join(" ")} cm`;
}

export async function stampPdf(
  pdf: Uint8Array,
  input: StampInput,
  /** Inter regular and bold, then fallbacks */
  files: FontFile[],
  hands: FontFile[],
): Promise<StampOutput> {
  if (!/^[0-9a-f]{32}$/.test(input.id)) throw new TypeError("id must be 32 hex characters");
  const src = await Pdf.open(pdf);
  const pages = await src.pages();
  const root = await src.catalog();
  const load = (f: FontFile, i: number) => new FontUse(parseTtf(f.data, f.name), `Ket${i}`);
  const fonts = [...files, ...hands].map(load);
  const text = fonts.slice(0, files.length);
  const hand = fonts.slice(files.length);
  const missing = new Set<string>();

  const known = (r: { s: string }) => {
    let out = "";
    for (const ch of r.s) {
      const ok = !ch.trim() || text.some((f) => f.has(ch.codePointAt(0) as number));
      if (!ok) missing.add(ch);
      out += ok ? ch : "?";
    }
    return out;
  };
  const cert = layout(
    JSON.parse(JSON.stringify(input.certificate), (_, v) =>
      v && typeof v === "object" && typeof v.s === "string" ? { ...v, s: known(v) } : v,
    ),
    text,
  );

  /** `s` as runs of one font: the wanted one, else the first that has the character */
  const runs = (s: string, order: FontUse[]) => {
    const out: { font: FontUse; s: string }[] = [];
    for (let ch of s) {
      let font = order.find((f) => f.has(ch.codePointAt(0) as number));
      if (!font) {
        if (ch.trim()) missing.add(ch);
        ch = "?";
        font = text[0];
      }
      const last = out.at(-1);
      if (last?.font === font) last.s += ch;
      else out.push({ font, s: ch });
    }
    return out;
  };
  const write = (s: string, order: FontUse[], x: number, y: number, size: number, max: number) => {
    const parts = runs(s, order);
    const wide = (at: number) =>
      parts.reduce(
        (w, p) =>
          w + [...p.s].reduce((n, c) => n + p.font.width(c.codePointAt(0) as number, at), 0),
        0,
      );
    const fit = Math.min(size, (size * max) / Math.max(wide(size), 1e-6));
    const show = parts
      .map((p) => `/${p.font.tag} ${num(fit)} Tf <${p.font.hex(p.s)}> Tj`)
      .join(" ");
    return `BT 1 0 0 1 ${num(x)} ${num(y)} Tm ${show} ET`;
  };

  const draw = (s: Stamp): string[] => {
    const ops: string[] = [];
    const small = Math.min(5.5, s.h / 5);
    const base = s.note ? small + 2.5 : 0;
    if (s.note) ops.push(`${NOTE} rg`, write(s.note, text, s.x + 1, s.y + 2, small, s.w - 2));
    if (s.strokes) {
      ops.push(`${INK} RG 1 J 1 j`, ink(s.strokes, s.x + 2, s.y + base, s.w - 4, s.h - base - 1));
    } else if (s.text) {
      const signed = s.kind === "signature" || s.kind === "initials";
      const room = s.h - base;
      const size = signed ? Math.min(room * 0.78, 30) : Math.min(room * 0.62, 10);
      const picked = signed ? hand[s.hand ?? 0] : undefined;
      if (signed && !picked) throw new TypeError("hand must be 0, 1 or 2");
      const order = picked ? [picked, hand[1], ...text] : text;
      const at = s.y + base + (signed ? room * 0.26 : (room - size) / 2 + size * 0.2);
      ops.push(`${signed ? INK : TEXT} rg`, write(s.text, order, s.x + 2, at, size, s.w - 4));
    }
    return ops;
  };

  const objs = new Objects(src.size);
  const changed: { n: number; g: number; body: string }[] = [];
  const byPage = new Map<number, string[]>();
  for (const s of input.stamps) {
    if (!pages[s.page - 1]) throw new TypeError(`the file has no page ${s.page}`);
    byPage.set(s.page, [...(byPage.get(s.page) ?? []), ...draw(s)]);
  }

  for (const f of cert.fields) {
    const mark = input.marks?.[f.role];
    if (mark) cert.pages[f.page - 1].ops.push(...draw({ ...f, ...mark, h: f.h - 2 }));
  }

  // every glyph is known once everything is drawn
  const used = objs.fonts(fonts);
  const own = new Map(
    used.map((f): [string, Obj] => {
      const [tag, n] = f.slice(1).split(" ");
      return [tag, new Ref(Number(n), 0)];
    }),
  );
  const open = byPage.size ? objs.stream("q\n") : 0;
  for (const [no, ops] of byPage) {
    const p = pages[no - 1];
    const old = await src.get(p.dict.get("Contents"));
    const before: Obj[] = Array.isArray(old) ? old : old ? [p.dict.get("Contents") as Obj] : [];
    // the page's own drawing may leave any state behind, so it is wrapped before the stamps follow
    const over = objs.stream(["\nQ q", upright(p), ...ops, "Q"].join("\n"));
    const font: Dict = new Map([
      ...((await src.dict(p.resources.get("Font"))) ?? new Map()),
      ...own,
    ]);
    const dict: Dict = new Map(p.dict);
    dict.set("Resources", new Map([...p.resources, ["Font", font]]));
    dict.set("Contents", [new Ref(open, 0), ...before, new Ref(over, 0)]);
    changed.push({ ...p.ref, body: serialize(dict) });
  }

  // --- the certificate and the seal ------------------------------------------------------------------------------

  const top = root.dict.get("Pages") as Ref;
  const tree = (await src.dict(top)) as Dict;
  const catalog: Dict = new Map(root.dict);
  const sealed = input.seal;
  let sig = 0;
  let widget = 0;
  if (sealed) {
    if (!/^D:\d{14}Z$/.test(sealed.at)) throw new TypeError("seal.at must be D:YYYYMMDDHHmmSSZ");
    sig = objs.add(
      "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /ETSI.CAdES.detached ",
      `/ByteRange [0 ${RANGE} ${RANGE} ${RANGE}] /Contents <`,
      "0".repeat(sealed.size * 2),
      `> /M (${sealed.at}) /Name ${str(sealed.name)} /Reason ${str(sealed.reason)} >>`,
    );
    widget = objs.add(
      "<< /Type /Annot /Subtype /Widget /FT /Sig /Rect [0 0 0 0] /F 132 ",
      `/T ${str(`Ket seal ${input.id.slice(0, 8)}`)} /V ${ref(sig)} >>`,
    );
    const form: Dict = new Map((await src.dict(root.dict.get("AcroForm"))) ?? []);
    const had = await src.get(form.get("Fields"));
    form.set("Fields", [...(Array.isArray(had) ? had : []), new Ref(widget, 0)]);
    // signatures exist, and the file may only be changed by appending
    form.set("SigFlags", 3);
    catalog.set("AcroForm", form);
    changed.push({ ...root.ref, body: serialize(catalog) });
  }
  const added = cert.pages.map((p, i) => {
    // a size, crop or rotation set for all pages of the file must not reach these
    const plain = ` /CropBox [0 0 ${num(cert.width)} ${num(cert.height)}] /Rotate 0`;
    const annots = widget && i === 0 ? [ref(widget)] : [];
    return objs.page(p, cert, used, top.n, annots, plain);
  });
  const kids = (await src.get(tree.get("Kids"))) as Obj[];
  changed.push({
    ...top,
    body: serialize(
      new Map([
        ...tree,
        ["Kids", [...kids, ...added.map((n) => new Ref(n, 0))]],
        ["Count", pages.length + added.length],
      ]),
    ),
  });

  // --- the update ------------------------------------------------------------------------------------------------

  const lead = latin1("\n");
  const head = pdf.length + lead.length;
  const { chunks, size, offsets } = objs.bytes(head);
  const entries = offsets.map((off, i) => ({ n: objs.start + i, g: 0, off }));
  let at = size;
  const parts = [lead, ...chunks];
  for (const c of changed) {
    const b = latin1(`${c.n} ${c.g} obj\n${c.body}\nendobj\n`);
    entries.push({ n: c.n, g: c.g, off: at });
    parts.push(b);
    at += b.length;
  }
  parts.push(latin1(xref(src, entries, at, objs.start + objs.list.length, input.id)));
  const update = concat(parts);
  if (!sealed) return { update, missing: [...missing] };

  // the seal covers the file except its own digits
  const body = String.fromCharCode.bind(null);
  let from = offsets[sig - objs.start] - pdf.length;
  while (body(...update.subarray(from, from + 11)) !== "/Contents <") from++;
  const start = pdf.length + from + 10;
  const end = start + sealed.size * 2 + 2;
  const range = [start, end, pdf.length + update.length - end];
  let r = offsets[sig - objs.start] - pdf.length;
  while (body(...update.subarray(r, r + 10)) !== RANGE) r++;
  range.forEach((n, i) => {
    update.set(latin1(String(n).padStart(10, "0")), r + i * 11);
  });
  return { update, missing: [...missing], contents: { at: start + 1, length: sealed.size * 2 } };
}

/** The cross-reference section of the update, of the kind the file already has: readers refuse a mix. */
export function xref(
  src: Pdf,
  entries: { n: number; g: number; off: number }[],
  at: number,
  next: number,
  id: string,
): string {
  const all = [...entries].sort((a, b) => a.n - b.n);
  if (src.xrefStream) all.push({ n: next, g: 0, off: at });
  const groups: (typeof all)[] = [];
  for (const e of all) {
    const g = groups.at(-1);
    if (g && (g.at(-1)?.n ?? 0) + 1 === e.n) g.push(e);
    else groups.push([e]);
  }
  const first = src.trailer.get("ID");
  const was = Array.isArray(first) && first[0] instanceof Str ? first[0] : new Str(id);
  const trailer: Dict = new Map<string, Obj>([
    ["Size", src.xrefStream ? next + 1 : next],
    ["Root", src.trailer.get("Root") as Obj],
    ["Prev", src.startxref],
    ["ID", [was, new Str(id)]],
  ]);
  const info = src.trailer.get("Info");
  if (info instanceof Ref) trailer.set("Info", info);
  const end = `\nstartxref\n${at}\n%%EOF\n`;
  if (!src.xrefStream) {
    const rows = groups.map(
      (g) =>
        `${g[0].n} ${g.length}\n` +
        g
          .map((e) => `${String(e.off).padStart(10, "0")} ${String(e.g).padStart(5, "0")} n \n`)
          .join(""),
    );
    return `xref\n${rows.join("")}trailer\n${serialize(trailer)}${end}`;
  }
  let data = "";
  for (const e of all)
    data += String.fromCharCode(
      1,
      (e.off >>> 24) & 255,
      (e.off >>> 16) & 255,
      (e.off >>> 8) & 255,
      e.off & 255,
      e.g >> 8,
      e.g & 255,
    );
  trailer.set("Type", new Name("XRef"));
  trailer.set("W", [1, 4, 2]);
  trailer.set(
    "Index",
    groups.flatMap((g) => [g[0].n, g.length]),
  );
  trailer.set("Length", data.length);
  return `${next} 0 obj\n${serialize(trailer)}\nstream\n${data}\nendstream\nendobj${end}`;
}

/** Strokes fitted into a box as one path, rounded at the middle of every two points (as the page draws them). */
function ink(strokes: [number, number][][], x: number, y: number, w: number, h: number): string {
  const all = strokes.flat();
  if (!all.length || !all.every((p) => p.length === 2 && p.every(Number.isFinite)))
    throw new TypeError("a drawn signature has no points");
  const xs = all.map((p) => p[0]);
  const ys = all.map((p) => p[1]);
  const min = (v: number[]) => v.reduce((a, b) => Math.min(a, b));
  const max = (v: number[]) => v.reduce((a, b) => Math.max(a, b));
  const [left, low] = [min(xs), max(ys)];
  const k = Math.min(w / Math.max(max(xs) - left, 1), h / Math.max(low - min(ys), 1));
  const at = ([a, b]: [number, number]) => [x + (a - left) * k, y + (low - b) * k];
  const xy = (p: number[]) => p.map(num).join(" ");
  const mid = (a: number[], b: number[]) => [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2];
  const out = [`${num(Math.min(1.4, Math.max(0.7, h / 24)))} w`];
  for (const s of strokes) {
    const p = s.map(at);
    if (!p.length) continue;
    out.push(`${xy(p[0])} m`);
    let from = p[0];
    for (let i = 1; i < p.length - 1; i++) {
      const to = mid(p[i], p[i + 1]);
      // a quadratic curve as a cubic one
      const c = (e: number[]) => [
        e[0] + (2 / 3) * (p[i][0] - e[0]),
        e[1] + (2 / 3) * (p[i][1] - e[1]),
      ];
      out.push(`${xy(c(from))} ${xy(c(to))} ${xy(to)} c`);
      from = to;
    }
    out.push(`${xy(p.at(-1) as number[])} l`);
  }
  return `${out.join("\n")}\nS`;
}
