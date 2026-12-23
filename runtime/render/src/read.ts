// A PDF reader for the signing step (plan 22 §14.5): the cross-reference data (tables, streams, object streams), the
// objects and the page tree of a file, enough to append an update to it. It reads files people upload, so everything
// it cannot follow is `UnreadablePdf` and never a guess: a wrong stamp on a contract is worse than none.

/** The file cannot be read or stamped; the message says what is wrong with it. */
export class UnreadablePdf extends Error {
  constructor(message: string) {
    super(message);
    this.name = "UnreadablePdf";
  }
}

export class Name {
  readonly v: string;
  constructor(v: string) {
    this.v = v;
  }
}
export class Ref {
  readonly n: number;
  readonly g: number;
  constructor(n: number, g: number) {
    this.n = n;
    this.g = g;
  }
}
/** a string, as hex */
export class Str {
  readonly hex: string;
  constructor(hex: string) {
    this.hex = hex;
  }
}
export class Stream {
  readonly dict: Dict;
  readonly at: number;
  constructor(dict: Dict, at: number) {
    this.dict = dict;
    this.at = at;
  }
}
export type Dict = Map<string, Obj>;
export type Obj = number | boolean | null | Name | Ref | Str | Obj[] | Dict | Stream;

type Entry = { off: number; g: number } | { stm: number; i: number } | null;
export interface PageInfo {
  ref: Ref;
  dict: Dict;
  resources: Dict;
  /** the visible box: left, bottom, width, height in user space */
  box: [number, number, number, number];
  rotate: 0 | 90 | 180 | 270;
}

const MAX_INFLATED = 64 * 1024 * 1024;
const MAX_DEPTH = 64;
const SPACE = new Set([0, 9, 10, 12, 13, 32]);
const DELIM = new Set([...SPACE, ...[..."()<>[]{}/%"].map((c) => c.charCodeAt(0))]);
const hex2 = (n: number) => n.toString(16).padStart(2, "0");

export function serialize(o: Obj): string {
  if (o === null || typeof o === "boolean") return String(o);
  // never the exponent form, which PDF does not have
  if (typeof o === "number") return Number.isInteger(o) ? o.toFixed(0) : String(+o.toFixed(6));
  if (o instanceof Name) {
    const esc = (c: string) => `#${hex2(c.charCodeAt(0))}`;
    return `/${o.v.replace(/[^!-~]|[#()<>[\]{}/%]/g, esc)}`;
  }
  if (o instanceof Ref) return `${o.n} ${o.g} R`;
  if (o instanceof Str) return `<${o.hex}>`;
  if (Array.isArray(o)) return `[${o.map(serialize).join(" ")}]`;
  if (o instanceof Stream) throw new UnreadablePdf("a stream is not an indirect object");
  return `<< ${[...o].map(([k, v]) => `${serialize(new Name(k))} ${serialize(v)}`).join(" ")} >>`;
}

class Lexer {
  readonly b: Uint8Array;
  p: number;
  constructor(b: Uint8Array, p = 0) {
    this.b = b;
    this.p = p;
  }

  skip() {
    for (;;) {
      while (SPACE.has(this.b[this.p])) this.p++;
      if (this.b[this.p] !== 0x25) return;
      while (this.p < this.b.length && this.b[this.p] !== 10 && this.b[this.p] !== 13) this.p++;
    }
  }
  /** a run of regular characters */
  word(): string {
    this.skip();
    let s = "";
    while (this.p < this.b.length && !DELIM.has(this.b[this.p]))
      s += String.fromCharCode(this.b[this.p++]);
    return s;
  }
  int(): number {
    const w = this.word();
    if (!/^\d{1,10}$/.test(w)) throw new UnreadablePdf("a number is missing in the file structure");
    return Number(w);
  }

  value(depth = 0): Obj {
    if (depth > MAX_DEPTH) throw new UnreadablePdf("its objects are nested too deeply");
    this.skip();
    const c = this.b[this.p];
    if (c === 0x2f) {
      this.p++;
      let s = "";
      while (this.p < this.b.length && !DELIM.has(this.b[this.p]))
        s += String.fromCharCode(this.b[this.p++]);
      return new Name(
        s.replace(/#([0-9a-fA-F]{2})/g, (_, h) => String.fromCharCode(parseInt(h, 16))),
      );
    }
    if (c === 0x28) return this.text();
    if (c === 0x5b) {
      this.p++;
      const out: Obj[] = [];
      for (;;) {
        this.skip();
        if (this.b[this.p] === 0x5d) {
          this.p++;
          return out;
        }
        out.push(this.value(depth + 1));
      }
    }
    if (c === 0x3c && this.b[this.p + 1] === 0x3c) return this.dict(depth);
    if (c === 0x3c) {
      let s = "";
      while (this.b[++this.p] !== 0x3e) {
        if (this.p >= this.b.length) throw new UnreadablePdf("a string has no end");
        if (!SPACE.has(this.b[this.p])) s += String.fromCharCode(this.b[this.p]);
      }
      this.p++;
      if (!/^[0-9a-fA-F]*$/.test(s)) throw new UnreadablePdf("a string is not valid");
      return new Str(s.length % 2 ? `${s}0` : s);
    }
    const w = this.word();
    if (w === "true") return true;
    if (w === "false") return false;
    if (w === "null") return null;
    if (/^\d+$/.test(w)) {
      const back = this.p;
      const g = this.word();
      if (/^\d{1,5}$/.test(g)) {
        this.skip();
        if (
          this.b[this.p] === 0x52 &&
          (this.p + 1 >= this.b.length || DELIM.has(this.b[this.p + 1]))
        ) {
          this.p++;
          return new Ref(Number(w), Number(g));
        }
      }
      this.p = back;
    }
    if (/^[+-]*(\d+\.?\d*|\.\d+)(-\d*)?$/.test(w))
      return parseFloat(w.replace(/^[+-]*(?=[+-])/, ""));
    throw new UnreadablePdf("an object cannot be read");
  }

  private dict(depth: number): Dict {
    this.p += 2;
    const out: Dict = new Map();
    for (;;) {
      this.skip();
      if (this.b[this.p] === 0x3e && this.b[this.p + 1] === 0x3e) {
        this.p += 2;
        return out;
      }
      const k = this.value(depth + 1);
      if (!(k instanceof Name)) throw new UnreadablePdf("a dictionary key is not a name");
      out.set(k.v, this.value(depth + 1));
    }
  }

  private text(): Str {
    let out = "";
    let open = 1;
    this.p++;
    for (;;) {
      if (this.p >= this.b.length) throw new UnreadablePdf("a string has no end");
      let c = this.b[this.p++];
      if (c === 0x28) open++;
      else if (c === 0x29 && --open === 0) return new Str(out);
      else if (c === 0x5c) {
        c = this.b[this.p++];
        const plain = "nrtbf".indexOf(String.fromCharCode(c));
        if (plain >= 0) c = [10, 13, 9, 8, 12][plain];
        else if (c >= 0x30 && c <= 0x37) {
          let v = c - 0x30;
          for (let i = 0; i < 2 && this.b[this.p] >= 0x30 && this.b[this.p] <= 0x37; i++)
            v = v * 8 + this.b[this.p++] - 0x30;
          c = v & 255;
        } else if (c === 13 || c === 10) {
          if (c === 13 && this.b[this.p] === 10) this.p++;
          continue;
        }
      }
      out += hex2(c);
    }
  }
}

async function inflate(data: Uint8Array): Promise<Uint8Array> {
  const out: Uint8Array[] = [];
  let size = 0;
  const reader = new Blob([data as Uint8Array<ArrayBuffer>])
    .stream()
    .pipeThrough(new DecompressionStream("deflate"))
    .getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.length;
    if (size > MAX_INFLATED) {
      await reader.cancel();
      throw new UnreadablePdf("one of its compressed parts is too large");
    }
    out.push(value);
  }
  const all = new Uint8Array(size);
  let at = 0;
  for (const c of out) {
    all.set(c, at);
    at += c.length;
  }
  return all;
}

/** Undoes the PNG row filters of a predictor ≥ 10. */
function unfilter(b: Uint8Array, columns: number, bpp: number): Uint8Array {
  const rows = Math.floor(b.length / (columns + 1));
  const out = new Uint8Array(rows * columns);
  for (let r = 0; r < rows; r++) {
    const type = b[r * (columns + 1)];
    for (let i = 0; i < columns; i++) {
      const at = r * columns + i;
      const left = i >= bpp ? out[at - bpp] : 0;
      const up = r ? out[at - columns] : 0;
      const corner = r && i >= bpp ? out[at - columns - bpp] : 0;
      const p = left + up - corner;
      const [a, u, c] = [Math.abs(p - left), Math.abs(p - up), Math.abs(p - corner)];
      const paeth = a <= u && a <= c ? left : u <= c ? up : corner;
      const add = [0, left, up, (left + up) >> 1, paeth][type];
      if (add === undefined) throw new UnreadablePdf("a compressed part uses an unknown filter");
      out[at] = b[r * (columns + 1) + 1 + i] + add;
    }
  }
  return out;
}

export class Pdf {
  readonly b: Uint8Array;
  trailer: Dict = new Map();
  /** where the newest cross-reference section starts, and whether it is a stream */
  startxref = 0;
  xrefStream = false;
  private readonly xref = new Map<number, Entry>();
  private readonly cache = new Map<number, Obj>();
  private readonly packed = new Map<number, Obj[]>();

  private constructor(b: Uint8Array) {
    this.b = b;
  }

  static async open(b: Uint8Array): Promise<Pdf> {
    const pdf = new Pdf(b);
    const tail = String.fromCharCode(...b.subarray(Math.max(0, b.length - 2048)));
    const at = /startxref\s+(\d{1,10})\s+%%EOF(?![\s\S]*startxref)/.exec(tail)?.[1];
    if (!at) throw new UnreadablePdf("it has no end marker (startxref), so it may be cut off");
    pdf.startxref = Number(at);
    const queue = [pdf.startxref];
    const seen = new Set<number>();
    for (let next = queue.shift(); next !== undefined; next = queue.shift()) {
      if (seen.has(next)) continue;
      seen.add(next);
      const { dict, stream } = await pdf.section(next);
      if (seen.size === 1) {
        pdf.trailer = dict;
        pdf.xrefStream = stream;
      }
      const [hybrid, prev] = [dict.get("XRefStm"), dict.get("Prev")];
      if (typeof hybrid === "number") queue.push(hybrid);
      if (typeof prev === "number") queue.push(prev);
    }
    if (pdf.trailer.has("Encrypt"))
      throw new UnreadablePdf("it is encrypted or protected with a password");
    return pdf;
  }

  /** one more than the highest object number */
  get size(): number {
    const s = this.trailer.get("Size");
    let max = typeof s === "number" ? s : 1;
    for (const n of this.xref.keys()) max = Math.max(max, n + 1);
    return max;
  }

  private async section(at: number): Promise<{ dict: Dict; stream: boolean }> {
    const lx = new Lexer(this.b, at);
    const back = lx.p;
    if (lx.word() === "xref") {
      for (;;) {
        const w = lx.word();
        if (w === "trailer") break;
        if (!/^\d+$/.test(w)) throw new UnreadablePdf("its cross-reference table is damaged");
        const first = Number(w);
        const count = lx.int();
        for (let i = 0; i < count; i++) {
          const off = lx.int();
          const g = lx.int();
          const used = lx.word();
          if (used !== "n" && used !== "f")
            throw new UnreadablePdf("its cross-reference table is damaged");
          if (!this.xref.has(first + i)) this.xref.set(first + i, used === "n" ? { off, g } : null);
        }
      }
      const dict = lx.value();
      if (!(dict instanceof Map)) throw new UnreadablePdf("it has no trailer");
      return { dict, stream: false };
    }
    lx.p = back;
    lx.int();
    lx.int();
    if (lx.word() !== "obj") throw new UnreadablePdf("its cross-reference data is damaged");
    const o = this.body(lx);
    if (!(o instanceof Stream)) throw new UnreadablePdf("its cross-reference data is damaged");
    const data = await this.data(o);
    const w = nums(o.dict.get("W"));
    const index = o.dict.has("Index") ? nums(o.dict.get("Index")) : [0, Number(o.dict.get("Size"))];
    const width = w.reduce((s, n) => s + n, 0);
    if (w.length < 3 || !(width > 0 && width <= 24))
      throw new UnreadablePdf("its cross-reference data is damaged");
    let p = 0;
    const field = (n: number, none: number) => {
      if (!n) return none;
      let v = 0;
      for (let i = 0; i < n; i++) v = v * 256 + data[p++];
      return v;
    };
    for (let s = 0; s + 1 < index.length; s += 2) {
      for (let i = 0; i < index[s + 1] && p + width <= data.length; i++) {
        const [t, a, b] = [field(w[0], 1), field(w[1], 0), field(w[2], 0)];
        const n = index[s] + i;
        if (!this.xref.has(n))
          this.xref.set(n, t === 1 ? { off: a, g: b } : t === 2 ? { stm: a, i: b } : null);
      }
    }
    return { dict: o.dict, stream: true };
  }

  /** the value after `n g obj`, with the start of its data when it is a stream */
  private body(lx: Lexer): Obj {
    const v = lx.value();
    if (!(v instanceof Map)) return v;
    if (lx.word() !== "stream") return v;
    if (this.b[lx.p] === 13) lx.p++;
    if (this.b[lx.p] === 10) lx.p++;
    return new Stream(v, lx.p);
  }

  async get(o: Obj | undefined, depth = 0): Promise<Obj> {
    if (!(o instanceof Ref)) return o ?? null;
    if (depth > 16) throw new UnreadablePdf("its objects refer to each other in a circle");
    const hit = this.cache.get(o.n);
    if (hit !== undefined) return hit;
    const e = this.xref.get(o.n);
    let v: Obj = null;
    if (e && "off" in e) {
      const lx = new Lexer(this.b, e.off);
      if (lx.int() !== o.n)
        throw new UnreadablePdf(`object ${o.n} is not where the file says it is`);
      lx.int();
      if (lx.word() !== "obj") throw new UnreadablePdf(`object ${o.n} is damaged`);
      v = await this.get(this.body(lx), depth + 1);
    } else if (e) {
      v = (await this.unpack(e.stm, depth))[e.i] ?? null;
    }
    this.cache.set(o.n, v);
    return v;
  }

  async dict(o: Obj | undefined): Promise<Dict | null> {
    const v = await this.get(o);
    return v instanceof Map ? v : null;
  }

  private async unpack(n: number, depth: number): Promise<Obj[]> {
    const hit = this.packed.get(n);
    if (hit) return hit;
    const s = await this.get(new Ref(n, 0), depth + 1);
    if (!(s instanceof Stream)) throw new UnreadablePdf(`object stream ${n} is missing`);
    const data = await this.data(s);
    const first = Number(await this.get(s.dict.get("First")));
    const count = Number(await this.get(s.dict.get("N")));
    const lx = new Lexer(data);
    const at: number[] = [];
    for (let i = 0; i < count; i++) {
      lx.int();
      at.push(first + lx.int());
    }
    const out = at.map((p) => new Lexer(data, p).value());
    this.packed.set(n, out);
    return out;
  }

  private async data(s: Stream): Promise<Uint8Array> {
    const n = await this.get(s.dict.get("Length"));
    if (typeof n !== "number" || n < 0 || s.at + n > this.b.length)
      throw new UnreadablePdf("the length of one of its parts is wrong");
    const raw = this.b.subarray(s.at, s.at + n);
    const only = async (key: string) => {
      const v = await this.get(s.dict.get(key));
      if (Array.isArray(v) && v.length > 1) throw new UnreadablePdf("it uses several filters");
      return this.get(Array.isArray(v) ? v[0] : v);
    };
    const filter = await only("Filter");
    if (filter === null) return raw;
    if (!(filter instanceof Name) || filter.v !== "FlateDecode")
      throw new UnreadablePdf("its structure uses a compression this server does not read");
    let out: Uint8Array;
    try {
      out = await inflate(raw);
    } catch (e) {
      if (e instanceof UnreadablePdf) throw e;
      // some writers count the line break before `endstream`
      let end = raw.length;
      while (end && (raw[end - 1] === 10 || raw[end - 1] === 13)) end--;
      try {
        out = await inflate(raw.subarray(0, end));
      } catch {
        throw new UnreadablePdf("one of its compressed parts is damaged");
      }
    }
    const parms = await only("DecodeParms");
    if (!(parms instanceof Map)) return out;
    const parm = async (k: string, none: number) => Number((await this.get(parms.get(k))) ?? none);
    const predictor = await parm("Predictor", 1);
    if (predictor === 1) return out;
    if (predictor < 10) throw new UnreadablePdf("it uses a compression this server does not read");
    const bits = (await parm("Colors", 1)) * (await parm("BitsPerComponent", 8));
    const columns = Math.ceil((bits * (await parm("Columns", 1))) / 8);
    if (!(columns > 0)) throw new UnreadablePdf("one of its compressed parts is damaged");
    return unfilter(out, columns, Math.max(1, bits >> 3));
  }

  async catalog(): Promise<{ ref: Ref; dict: Dict }> {
    const ref = this.trailer.get("Root");
    const dict = await this.dict(ref);
    if (!(ref instanceof Ref) || !dict) throw new UnreadablePdf("it has no document catalog");
    const form = await this.dict(dict.get("AcroForm"));
    if (form?.has("XFA"))
      throw new UnreadablePdf("it is an XFA form, which only Adobe Reader fills in");
    return { ref, dict };
  }

  async pages(): Promise<PageInfo[]> {
    const { dict } = await this.catalog();
    const out: PageInfo[] = [];
    const seen = new Set<number>();
    const walk = async (ref: Obj | undefined, above: Dict) => {
      const d = await this.dict(ref);
      if (!(ref instanceof Ref) || !d || seen.has(ref.n) || seen.size > 50_000)
        throw new UnreadablePdf("its list of pages is damaged");
      seen.add(ref.n);
      const own: Dict = new Map(above);
      for (const k of ["Resources", "MediaBox", "CropBox", "Rotate"]) {
        const v = d.get(k);
        if (v !== undefined && v !== null) own.set(k, v);
      }
      const kids = await this.get(d.get("Kids"));
      if (Array.isArray(kids)) {
        for (const k of kids) await walk(k, own);
        return;
      }
      const media = await this.rect(own.get("MediaBox"));
      if (!media) throw new UnreadablePdf("one of its pages has no size");
      const crop = (await this.rect(own.get("CropBox"))) ?? media;
      const x0 = Math.max(media[0], crop[0]);
      const y0 = Math.max(media[1], crop[1]);
      const [w, h] = [Math.min(media[2], crop[2]) - x0, Math.min(media[3], crop[3]) - y0];
      if (!(w > 0 && h > 0)) throw new UnreadablePdf("one of its pages has no size");
      const turn = Number((await this.get(own.get("Rotate"))) ?? 0);
      out.push({
        ref,
        dict: d,
        resources: (await this.dict(own.get("Resources"))) ?? new Map(),
        box: [x0, y0, w, h],
        rotate: ((((turn % 360) + 360) % 360) as PageInfo["rotate"]) || 0,
      });
    };
    await walk(dict.get("Pages"), new Map());
    if (!out.length) throw new UnreadablePdf("it has no pages");
    return out;
  }

  private async rect(o: Obj | undefined): Promise<[number, number, number, number] | null> {
    const v = await this.get(o);
    if (!Array.isArray(v) || v.length !== 4) return null;
    const [a, b, c, d] = nums(await Promise.all(v.map((x) => this.get(x))));
    return [Math.min(a, c), Math.min(b, d), Math.max(a, c), Math.max(b, d)];
  }
}

function nums(o: Obj | undefined): number[] {
  if (!Array.isArray(o) || !o.every((n) => typeof n === "number" && Number.isFinite(n)))
    throw new UnreadablePdf("a list of numbers is damaged");
  return o as number[];
}
