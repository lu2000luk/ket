// The `legal-pdf` pipeline (plan 22 §14.5): the blocks `Ket.Legal.Markdown` parsed from a rendered document →
// an A4 or Letter PDF, plus the box of every signature, initials and date field, so the signing step can stamp into
// it. Deterministic: see `pdf.ts`.
import { FontUse, num, type Page, type PageLink, writePdf } from "./pdf.ts";
import { parseTtf } from "./ttf.ts";

export type FieldKind = "signature" | "initials" | "date_signed";
export interface TextRun {
  s: string;
  /** bold, italic, link target */
  b?: boolean;
  i?: boolean;
  u?: string;
}
export interface FieldRun {
  f: FieldKind;
  /** the signer role that fills it */
  w: string;
  /** the caption under the box */
  l: string;
}
export type Run = TextRun | FieldRun;
export type Block =
  | { t: "h"; l: number; r: Run[] }
  /** a paragraph; `q` its quote depth */
  | { t: "p"; r: Run[]; q?: number }
  /** a list item (`m` its marker, null for a further paragraph of the item) at nesting depth `d` (0 = top) */
  | { t: "li"; d: number; m: string | null; r: Run[] }
  /** a table: header cells, rows, column alignments */
  | { t: "tb"; h: Run[][]; rows: Run[][][]; a: ("l" | "c" | "r")[] }
  | { t: "hr" }
  | { t: "pb" };

export interface LegalInput {
  blocks: Block[];
  title: string;
  lang: string;
  paper: "a4" | "letter";
  /** the left footer: document number and version */
  footer: string;
  /** 32 hex characters, the PDF file id (a hash of the document) */
  id: string;
}

/** A field box: 1-based page, PDF points from the bottom left corner. */
export interface FieldBox {
  kind: FieldKind;
  role: string;
  page: number;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface LegalOutput {
  pdf: Uint8Array;
  pages: number;
  fields: FieldBox[];
}

/** Characters no loaded font can draw: the document is refused, a legal text with holes is worse than none. */
export class MissingGlyphs extends Error {
  readonly chars: string[];
  constructor(chars: string[]) {
    super(chars.join(""));
    this.name = "MissingGlyphs";
    this.chars = chars;
  }
}

const PAPER = { a4: [595.28, 841.89], letter: [612, 792] } as const;
const MARGIN = 62;
const FOOTER = 34;
const BODY = 10;
const LEAD = 1.5;
const SIZES = [18, 13.5, 11.5, 10, 10, 10];
const CELL = 8.8;
const PAD = 5;
const INDENT = 18;
const BOX: Record<FieldKind, [number, number]> = {
  signature: [180, 42],
  initials: [56, 28],
  date_signed: [110, 22],
};
const CAPTION = 7;
const INK = "0.1 0.1 0.12";
const MUTED = "0.42 0.43 0.46";
const LINE = "0.78 0.79 0.81";
const LINK = "0.13 0.32 0.72";
const CJK =
  /[\u2e80-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]|[\ud840-\ud87f][\udc00-\udfff]/u;

interface Style {
  size: number;
  bold: boolean;
  color: string;
}
interface Text {
  font: FontUse;
  text: string;
  w: number;
  i: boolean;
  u?: string;
}
interface Field {
  field: FieldRun;
  w: number;
  h: number;
}
type Frag = Text | Field;
/** fragments with no line break between them; `sp`: a space precedes, `br`: a forced line break precedes */
interface Word {
  frags: Frag[];
  w: number;
  sp: boolean;
  br: boolean;
}
interface Line {
  words: Word[];
  w: number;
  h: number;
}

const isField = (f: Frag): f is Field => "field" in f;

export type FontFile = { name: string; data: Uint8Array };

export function legalPdf(
  input: LegalInput,
  /** TrueType files: regular, bold, then fallbacks for characters those two lack */
  files: FontFile[],
): LegalOutput {
  const fonts = files.map((f, i) => new FontUse(parseTtf(f.data, f.name), `F${i}`));
  const { width, height, pages, fields, missing } = layout(input, fonts);
  if (missing.length) throw new MissingGlyphs(missing);
  const pdf = writePdf({
    width,
    height,
    title: input.title,
    lang: input.lang,
    id: input.id,
    fonts,
    pages,
  });
  return { pdf, pages: pages.length, fields };
}

/** The pages of a document before they are written; `missing` lists characters no font has. */
export function layout(input: LegalInput, fonts: FontUse[]) {
  if (!input || !Array.isArray(input.blocks)) throw new TypeError("blocks is required");
  const paper = PAPER[input.paper];
  if (!paper) throw new TypeError("paper must be a4 or letter");
  if (!/^[0-9a-f]{32}$/.test(input.id)) throw new TypeError("id must be 32 hex characters");
  const [W, H] = paper;
  const [regular, bold, ...extra] = fonts;
  const missing = new Set<string>();
  const pages: Page[] = [];
  const fields: FieldBox[] = [];
  let page: Page;
  let y = 0;

  const newPage = () => {
    page = { ops: [], links: [] };
    pages.push(page);
    y = H - MARGIN;
  };
  const room = () => y - MARGIN;
  const need = (h: number) => {
    if (room() < h && y < H - MARGIN) newPage();
  };
  const fontFor = (cp: number, ch: string, isBold: boolean): FontUse => {
    const main = isBold ? bold : regular;
    if (main.has(cp)) return main;
    const other = extra.find((f) => f.has(cp));
    if (!other) missing.add(ch);
    return other ?? main;
  };

  // --- text to words and lines ---------------------------------------------------------------------------------

  const words = (runs: Run[], st: Style): Word[] => {
    const out: Word[] = [];
    let cur: Word | null = null;
    let sp = false;
    let br = false;
    const open = () => {
      if (!cur) {
        cur = { frags: [], w: 0, sp, br };
        out.push(cur);
        sp = false;
        br = false;
      }
      return cur;
    };
    for (const r of runs) {
      if ("f" in r) {
        const [w, h] = BOX[r.f];
        const word = open();
        word.frags.push({ field: r, w, h });
        word.w += w;
        continue;
      }
      for (const ch of r.s) {
        if (ch === "\n") {
          cur = null;
          br = true;
          continue;
        }
        if (ch === " " || ch === "\t") {
          cur = null;
          sp = true;
          continue;
        }
        const wide = CJK.test(ch);
        if (wide) cur = null;
        const cp = ch.codePointAt(0) as number;
        const font = fontFor(cp, ch, st.bold || r.b === true);
        const w = font.width(cp, st.size);
        const word = open();
        const last = word.frags.at(-1);
        if (last && !isField(last) && last.font === font && last.i === !!r.i && last.u === r.u) {
          last.text += ch;
          last.w += w;
        } else word.frags.push({ font, text: ch, w, i: !!r.i, u: r.u });
        word.w += w;
        if (wide) cur = null;
      }
    }
    return out;
  };

  const space = (st: Style) => (st.bold ? bold : regular).width(32, st.size);

  /** a word wider than the line (a URL, a hash), cut into pieces that fit */
  const cut = (word: Word, max: number, st: Style): Word[] => {
    const out: Word[] = [];
    let cur: Word = { frags: [], w: 0, sp: word.sp, br: word.br };
    for (const f of word.frags) {
      const bits: Frag[] = isField(f)
        ? [f]
        : [...f.text].map((ch) => ({
            ...f,
            text: ch,
            w: f.font.width(ch.codePointAt(0) as number, st.size),
          }));
      for (const b of bits) {
        if (cur.w + b.w > max && cur.frags.length) {
          out.push(cur);
          cur = { frags: [], w: 0, sp: false, br: false };
        }
        const last = cur.frags.at(-1);
        if (
          last &&
          !isField(last) &&
          !isField(b) &&
          last.font === b.font &&
          last.i === b.i &&
          last.u === b.u
        ) {
          last.text += b.text;
          last.w += b.w;
        } else cur.frags.push({ ...b });
        cur.w += b.w;
      }
    }
    out.push(cur);
    return out;
  };

  const lines = (runs: Run[], st: Style, max: number): Line[] => {
    const base = st.size * LEAD;
    const out: Line[] = [];
    let cur: Line = { words: [], w: 0, h: base };
    const flush = () => {
      out.push(cur);
      cur = { words: [], w: 0, h: base };
    };
    for (const whole of words(runs, st)) {
      for (const word of whole.w > max ? cut(whole, max, st) : [whole]) {
        const gap = word.sp && cur.words.length ? space(st) : 0;
        if (word.br || (cur.words.length && cur.w + gap + word.w > max)) {
          if (cur.words.length || word.br) flush();
        }
        const lead = word.sp && cur.words.length ? space(st) : 0;
        cur.words.push({ ...word, sp: lead > 0 });
        cur.w += lead + word.w;
        for (const f of word.frags) if (isField(f)) cur.h = Math.max(cur.h, f.h + CAPTION + 14);
      }
    }
    if (cur.words.length) flush();
    return out;
  };

  // --- drawing -------------------------------------------------------------------------------------------------

  const show = (
    font: FontUse,
    text: string,
    x: number,
    at: number,
    size: number,
    italic: boolean,
  ) =>
    `BT /${font.tag} ${num(size)} Tf 1 0 ${italic ? "0.2" : "0"} 1 ${num(x)} ${num(at)} Tm ` +
    `<${font.hex(text)}> Tj ET`;
  const fill = (x: number, at: number, w: number, h: number, color: string) =>
    page.ops.push(`${color} rg ${num(x)} ${num(at)} ${num(w)} ${num(h)} re f`);

  /** draws `line` with its top at `top` */
  const draw = (line: Line, x: number, top: number, st: Style) => {
    const tall = line.h > st.size * LEAD;
    const baseline = tall ? top - line.h + CAPTION + 8 : top - st.size * 1.12;
    let color = "";
    for (const word of line.words) {
      let lead = word.sp ? " " : "";
      if (lead) x += space(st);
      for (const f of word.frags) {
        if (isField(f)) {
          box(f, x, baseline);
          color = "";
        } else {
          const c = f.u ? LINK : st.color;
          if (c !== color) page.ops.push(`${c} rg`);
          color = c;
          // the space is drawn with the word it precedes, so copied text keeps it
          const from = lead ? x - f.font.width(32, st.size) : x;
          page.ops.push(show(f.font, lead + f.text, from, baseline, st.size, f.i));
          if (f.u) link(f.u, [x, baseline - 2, x + f.w, baseline + st.size * 0.8]);
        }
        lead = "";
        x += f.w;
      }
    }
  };
  const link = (url: string, rect: PageLink["rect"]) => {
    if (/^(https?:\/\/|mailto:)[\x21-\x7e]+$/.test(url)) page.links.push({ url, rect });
  };
  const box = (f: Field, x: number, at: number) => {
    const [w, h] = [f.w - 8, f.h];
    fields.push({
      kind: f.field.f,
      role: f.field.w,
      page: pages.length,
      x: r2(x),
      y: r2(at),
      w: r2(w),
      h,
    });
    fill(x, at - 0.5, w, 0.6, LINE);
    const cap = lines([{ s: f.field.l }], { size: CAPTION, bold: false, color: MUTED }, w)[0];
    if (cap) draw(cap, x, at - 1.5, { size: CAPTION, bold: false, color: MUTED });
  };

  /** lines from the current position, over as many pages as they need */
  const flow = (ls: Line[], x: number, st: Style, before?: (top: number, h: number) => void) => {
    // no single line of a longer paragraph alone at the bottom of a page
    if (ls.length > 1) need(ls[0].h + ls[1].h);
    for (const l of ls) {
      need(l.h);
      before?.(y, l.h);
      draw(l, x, y, st);
      y -= l.h;
    }
  };

  const table = (b: Extract<Block, { t: "tb" }>) => {
    const cols = b.h.length;
    const all = [b.h, ...b.rows];
    const style = (row: number): Style => ({ size: CELL, bold: row === 0, color: INK });
    const nat = Array.from({ length: cols }, () => 0);
    const min = Array.from({ length: cols }, () => 0);
    all.forEach((row, ri) => {
      for (let c = 0; c < cols; c++) {
        const st = style(ri);
        const ws = words(row[c] ?? [], st);
        const natural = ws.reduce((s, w) => s + w.w + (w.sp ? space(st) : 0), 0);
        nat[c] = Math.max(nat[c], natural);
        min[c] = Math.max(min[c], Math.min(150, Math.max(0, ...ws.map((w) => w.w))));
      }
    });
    const widths = columns(nat, min, W - 2 * MARGIN - cols * 2 * PAD);

    const cells = all.map((row, ri) => widths.map((w, c) => lines(row[c] ?? [], style(ri), w)));
    const height = (row: Line[][], from: number) => {
      const h = Math.max(CELL * LEAD, ...row.flat().map((l) => l.h));
      const count = Math.max(1, ...row.map((c) => c.length)) - from;
      return { h, count };
    };
    const rowSlice = (row: Line[][], ri: number, from: number, count: number, h: number) => {
      const top = y;
      const tall = count * h + 2 * PAD;
      if (ri === 0) fill(MARGIN, top - tall, W - 2 * MARGIN, tall, "0.955 0.957 0.962");
      let x = MARGIN;
      row.forEach((cell, c) => {
        cell.slice(from, from + count).forEach((l, i) => {
          const slack = widths[c] - l.w;
          const dx = b.a[c] === "r" ? slack : b.a[c] === "c" ? slack / 2 : 0;
          draw(l, x + PAD + dx, top - PAD - i * h, style(ri));
        });
        x += widths[c] + 2 * PAD;
      });
      y -= tall;
      fill(MARGIN, y, W - 2 * MARGIN, 0.5, LINE);
    };
    const header = () => {
      const { h, count } = height(cells[0], 0);
      rowSlice(cells[0], 0, 0, count, h);
    };
    const headerTall = height(cells[0], 0).count * height(cells[0], 0).h + 2 * PAD;
    const first = cells[1] ? height(cells[1], 0) : { h: 0, count: 0 };
    need(headerTall + Math.min(first.count, 3) * first.h + 2 * PAD);
    header();
    cells.slice(1).forEach((row, i) => {
      let from = 0;
      for (;;) {
        const { h, count } = height(row, from);
        if (count <= 0) break;
        let fit = Math.floor((room() - 2 * PAD) / h);
        // a row moves to the next page whole when it fits there; only a taller one is split
        const whole = count * h + 2 * PAD <= H - 2 * MARGIN - headerTall;
        if (fit < (whole ? count : 1)) {
          newPage();
          header();
          fit = Math.max(1, Math.floor((room() - 2 * PAD) / h));
        }
        const take = Math.min(fit, count);
        rowSlice(row, i + 1, from, take, h);
        from += take;
      }
    });
    y -= 9;
  };

  // --- blocks --------------------------------------------------------------------------------------------------

  newPage();
  const body: Style = { size: BODY, bold: false, color: INK };
  const width = W - 2 * MARGIN;
  for (const b of input.blocks) {
    switch (b.t) {
      case "h": {
        const size = SIZES[Math.min(6, Math.max(1, b.l)) - 1];
        const st = { size, bold: true, color: INK };
        const ls = lines(b.r, st, width);
        const h = ls.reduce((s, l) => s + l.h, 0);
        if (y < H - MARGIN) y -= size * 0.7;
        // a heading stays with the text it names
        need(h + 3 * BODY * LEAD);
        flow(ls, MARGIN, st);
        y -= size * 0.25;
        break;
      }
      case "p": {
        const inset = 14 * (b.q ?? 0);
        const st = b.q ? { ...body, color: MUTED } : body;
        flow(lines(b.r, st, width - inset), MARGIN + inset, st, (top, h) => {
          for (let d = 0; d < (b.q ?? 0); d++) fill(MARGIN + d * 14, top - h, 1.5, h, LINE);
        });
        y -= 6;
        break;
      }
      case "li": {
        const x = MARGIN + INDENT * (b.d + 1);
        const ls = lines(b.r, body, W - MARGIN - x);
        const mark = b.m === null ? null : lines([{ s: b.m }], body, 60)[0];
        let first = true;
        if (!ls.length) ls.push({ words: [], w: 0, h: BODY * LEAD });
        flow(ls, x, body, (top) => {
          if (first && mark) draw(mark, x - Math.max(mark.w + 5, 12), top, body);
          first = false;
        });
        y -= 3;
        break;
      }
      case "tb":
        table(b);
        break;
      case "hr":
        need(20);
        y -= 8;
        fill(MARGIN, y, width, 0.6, LINE);
        y -= 10;
        break;
      case "pb":
        if (y < H - MARGIN) newPage();
        break;
      default:
        throw new TypeError("unknown block");
    }
  }

  const foot: Style = { size: 7.5, bold: false, color: MUTED };
  const count = pages.length;
  pages.forEach((p, i) => {
    page = p;
    const no = lines([{ s: `${i + 1} / ${count}` }], foot, 80)[0];
    const left = lines([{ s: input.footer }], foot, width - 90)[0];
    if (left) draw(left, MARGIN, FOOTER, foot);
    draw(no, W - MARGIN - no.w, FOOTER, foot);
  });

  return { width: W, height: H, pages, fields, missing: [...missing] };
}

const r2 = (n: number) => Math.round(n * 100) / 100;

/**
 * Column widths summing to `avail`: a column narrower than its fair share keeps its natural width, the others share
 * the rest between their longest word and their natural width.
 */
function columns(nat: number[], min: number[], avail: number): number[] {
  const total = (v: number[]) => v.reduce((s, x) => s + x, 0);
  if (total(nat) <= avail) return nat.map((w) => w + (avail - total(nat)) / nat.length);
  const out: number[] = [];
  let open = nat.map((_, c) => c);
  let left = avail;
  for (;;) {
    const fits = open.filter((c) => nat[c] <= left / open.length);
    if (!fits.length) break;
    for (const c of fits) {
      out[c] = nat[c];
      left -= nat[c];
    }
    open = open.filter((c) => !fits.includes(c));
  }
  const m = total(open.map((c) => min[c]));
  const n = total(open.map((c) => nat[c]));
  for (const c of open)
    out[c] = m >= left ? (min[c] * left) / m : min[c] + ((nat[c] - min[c]) * (left - m)) / (n - m);
  return out;
}
