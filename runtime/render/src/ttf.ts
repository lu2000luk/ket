// A small TrueType reader and subsetter for the PDF writer (`pdf.ts`): metrics, the Unicode cmap and a renumbered
// `glyf` subset. pdf-lib and fontkit are not in the lockfile (plan 22 §14.5 as built), and a legal document needs
// only this much. CFF (`OTTO`) and collection (`ttcf`) files are refused.

export interface Font {
  name: string;
  upem: number;
  ascent: number;
  descent: number;
  capHeight: number;
  bbox: [number, number, number, number];
  /** glyph id of a code point, 0 when the font has none */
  glyph(cp: number): number;
  advance(gid: number): number;
  /** a font file of `gids` (their index is the new glyph id; `gids[0]` must be 0), composite parts appended */
  subset(gids: number[]): Uint8Array;
}

const view = (b: Uint8Array) => new DataView(b.buffer, b.byteOffset, b.byteLength);

export function parseTtf(bytes: Uint8Array, name: string): Font {
  const d = view(bytes);
  if (bytes.length < 12 || d.getUint32(0) !== 0x00010000)
    throw new TypeError(`font ${name} is not a TrueType (.ttf, glyf outlines) file`);
  const tables = new Map<string, Uint8Array>();
  for (let i = 0; i < d.getUint16(4); i++) {
    const at = 12 + i * 16;
    const tag = String.fromCharCode(...bytes.subarray(at, at + 4));
    const off = d.getUint32(at + 8);
    tables.set(tag, bytes.subarray(off, off + d.getUint32(at + 12)));
  }
  const table = (tag: string) => {
    const t = tables.get(tag);
    if (!t) throw new TypeError(`font ${name} has no ${tag} table`);
    return t;
  };
  const head = view(table("head"));
  const hhea = view(table("hhea"));
  const hmtx = view(table("hmtx"));
  const loca = view(table("loca"));
  const glyf = table("glyf");
  const metrics = hhea.getUint16(34);
  const long = head.getInt16(50) === 1;
  const offset = (gid: number) => (long ? loca.getUint32(gid * 4) : loca.getUint16(gid * 2) * 2);
  const outline = (gid: number) => glyf.subarray(offset(gid), offset(gid + 1));
  const advance = (gid: number) => hmtx.getUint16(Math.min(gid, metrics - 1) * 4);
  const lsb = (gid: number) =>
    hmtx.getInt16(gid < metrics ? gid * 4 + 2 : metrics * 4 + (gid - metrics) * 2);
  const os2 = tables.has("OS/2") ? view(table("OS/2")) : null;
  const ascent = hhea.getInt16(4);

  return {
    name,
    upem: head.getUint16(18),
    ascent,
    descent: hhea.getInt16(6),
    capHeight: os2 && os2.getUint16(0) >= 2 ? os2.getInt16(88) : ascent,
    bbox: [head.getInt16(36), head.getInt16(38), head.getInt16(40), head.getInt16(42)],
    glyph: cmap(view(table("cmap")), name),
    advance,
    subset(gids) {
      const order = [...gids];
      const index = new Map(order.map((g, i) => [g, i]));
      const glyphs: Uint8Array[] = [];
      // `order` grows while composite glyphs name parts that are not in it yet
      for (let i = 0; i < order.length; i++) {
        const g = outline(order[i]).slice();
        for (const at of parts(g)) {
          const v = view(g);
          const old = v.getUint16(at);
          let to = index.get(old);
          if (to === undefined) {
            to = order.length;
            order.push(old);
            index.set(old, to);
          }
          v.setUint16(at, to);
        }
        glyphs.push(g);
      }
      const n = order.length;
      const out = new Map<string, Uint8Array>();
      for (const tag of ["cvt ", "fpgm", "prep"]) {
        const t = tables.get(tag);
        if (t) out.set(tag, t);
      }
      const offsets = new Uint8Array((n + 1) * 4);
      let size = 0;
      glyphs.forEach((g, i) => {
        view(offsets).setUint32(i * 4, size);
        size += (g.length + 3) & ~3;
      });
      view(offsets).setUint32(n * 4, size);
      const body = new Uint8Array(size);
      glyphs.forEach((g, i) => {
        body.set(g, view(offsets).getUint32(i * 4));
      });
      const widths = new Uint8Array(n * 4);
      order.forEach((g, i) => {
        view(widths).setUint16(i * 4, advance(g));
        view(widths).setInt16(i * 4 + 2, lsb(g));
      });
      const patched = (tag: string, at: number, v: number) => {
        const t = table(tag).slice();
        view(t).setUint16(at, v);
        return t;
      };
      const h = patched("head", 50, 1);
      view(h).setUint32(8, 0);
      out.set("glyf", body);
      out.set("head", h);
      out.set("hhea", patched("hhea", 34, n));
      out.set("hmtx", widths);
      out.set("loca", offsets);
      out.set("maxp", patched("maxp", 4, n));
      return sfnt(out);
    },
  };
}

/** Byte offsets of the component glyph ids of a composite glyph (none for a simple one). */
function parts(g: Uint8Array): number[] {
  const at: number[] = [];
  if (g.length < 12 || view(g).getInt16(0) >= 0) return at;
  const v = view(g);
  let p = 10;
  for (;;) {
    const flags = v.getUint16(p);
    at.push(p + 2);
    p += 4 + (flags & 1 ? 4 : 2) + (flags & 8 ? 2 : flags & 0x40 ? 4 : flags & 0x80 ? 8 : 0);
    if (!(flags & 0x20)) return at;
  }
}

function cmap(d: DataView, name: string): (cp: number) => number {
  let best = -1;
  let rank = 0;
  for (let i = 0; i < d.getUint16(2); i++) {
    const at = 4 + i * 8;
    const off = d.getUint32(at + 4);
    const unicode = d.getUint16(at) === 0 || (d.getUint16(at) === 3 && d.getUint16(at + 2) !== 0);
    const r = unicode ? ({ 12: 2, 4: 1 }[d.getUint16(off)] ?? 0) : 0;
    if (r > rank) {
      rank = r;
      best = off;
    }
  }
  if (best < 0) throw new TypeError(`font ${name} has no Unicode cmap`);
  if (rank === 2)
    return (cp) => {
      let lo = 0;
      let hi = d.getUint32(best + 12) - 1;
      while (lo <= hi) {
        const mid = (lo + hi) >> 1;
        const at = best + 16 + mid * 12;
        if (cp < d.getUint32(at)) hi = mid - 1;
        else if (cp > d.getUint32(at + 4)) lo = mid + 1;
        else return d.getUint32(at + 8) + cp - d.getUint32(at);
      }
      return 0;
    };
  const segs = d.getUint16(best + 6) / 2;
  const end = best + 14;
  const start = end + segs * 2 + 2;
  return (cp) => {
    if (cp > 0xffff) return 0;
    for (let i = 0; i < segs; i++) {
      if (cp > d.getUint16(end + i * 2)) continue;
      const first = d.getUint16(start + i * 2);
      if (cp < first) return 0;
      const delta = d.getUint16(start + segs * 2 + i * 2);
      const ro = start + segs * 4 + i * 2;
      const range = d.getUint16(ro);
      if (range === 0) return (cp + delta) & 0xffff;
      const g = d.getUint16(ro + range + (cp - first) * 2);
      return g === 0 ? 0 : (g + delta) & 0xffff;
    }
    return 0;
  };
}

function sum32(b: Uint8Array): number {
  let s = 0;
  for (let i = 0; i < b.length; i += 4)
    s =
      (s +
        (((b[i] << 24) | ((b[i + 1] ?? 0) << 16) | ((b[i + 2] ?? 0) << 8) | (b[i + 3] ?? 0)) >>>
          0)) >>>
      0;
  return s;
}

function sfnt(tables: Map<string, Uint8Array>): Uint8Array {
  const tags = [...tables.keys()].sort();
  const n = tags.length;
  const log = Math.floor(Math.log2(n));
  let off = 12 + n * 16;
  const out = new Uint8Array(tags.reduce((s, t) => s + ((tables.get(t)?.length ?? 0) + 3), off));
  const d = view(out);
  d.setUint32(0, 0x00010000);
  d.setUint16(4, n);
  d.setUint16(6, 16 << log);
  d.setUint16(8, log);
  d.setUint16(10, n * 16 - (16 << log));
  let head = 0;
  tags.forEach((tag, i) => {
    const t = tables.get(tag) as Uint8Array;
    const at = 12 + i * 16;
    for (let c = 0; c < 4; c++) out[at + c] = tag.charCodeAt(c);
    d.setUint32(at + 4, sum32(t));
    d.setUint32(at + 8, off);
    d.setUint32(at + 12, t.length);
    out.set(t, off);
    if (tag === "head") head = off;
    off += (t.length + 3) & ~3;
  });
  const file = out.slice(0, off);
  view(file).setUint32(head + 8, (0xb1b0afba - sum32(file)) >>> 0);
  return file;
}
