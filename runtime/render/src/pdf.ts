// The PDF writer of the legal documents (plan 22 §14.5): PDF 1.7, one content stream per page, TrueType fonts
// embedded as Identity-H subsets with a ToUnicode map (text can be copied and searched). Nothing is compressed and
// nothing reads a clock or a random source, so the same input always gives the same bytes on every engine: the hash
// a signer sees stays the hash of the file.
import type { Font } from "./ttf.ts";

/** Glyphs of one font used by a document, renumbered in order of first use. */
export class FontUse {
  readonly font: Font;
  readonly gids: number[] = [0];
  private readonly cps: number[] = [0];
  private readonly ids = new Map<number, number>();
  constructor(font: Font) {
    this.font = font;
  }

  has(cp: number): boolean {
    return this.font.glyph(cp) !== 0;
  }
  width(cp: number, size: number): number {
    return (this.font.advance(this.font.glyph(cp)) * size) / this.font.upem;
  }
  /** `text` as the hex string of its glyphs */
  hex(text: string): string {
    let out = "";
    for (const ch of text) {
      const cp = ch.codePointAt(0) as number;
      let id = this.ids.get(cp);
      if (id === undefined) {
        id = this.gids.length;
        this.gids.push(this.font.glyph(cp));
        this.cps.push(cp);
        this.ids.set(cp, id);
      }
      out += hex4(id);
    }
    return out;
  }
  /** `<glyph> <utf-16>` pairs for the ToUnicode map */
  unicode(): string[] {
    return this.cps
      .slice(1)
      .map((cp, i) => `<${hex4(i + 1)}> <${utf16(String.fromCodePoint(cp))}>`);
  }
}

const hex4 = (n: number) => n.toString(16).toUpperCase().padStart(4, "0");
const utf16 = (s: string) => {
  let out = "";
  for (let i = 0; i < s.length; i++) out += hex4(s.charCodeAt(i));
  return out;
};
/** a PDF text string (UTF-16BE with a BOM) */
const str = (s: string) => `<FEFF${utf16(s)}>`;
/** a PDF number: at most 2 decimals, never exponent form or `-0` */
export const num = (n: number) => String(Math.round(n * 100) / 100 + 0);

export interface PageLink {
  rect: [number, number, number, number];
  url: string;
}
export interface Page {
  ops: string[];
  links: PageLink[];
}
export interface PdfDoc {
  width: number;
  height: number;
  title: string;
  lang: string;
  /** 32 hex characters: the file id */
  id: string;
  fonts: FontUse[];
  pages: Page[];
}

export function writePdf(doc: PdfDoc): Uint8Array {
  const objs: (string | Uint8Array)[][] = [];
  const add = (...body: (string | Uint8Array)[]) => objs.push(body);
  const ref = (n: number) => `${n} 0 R`;
  const stream = (data: string | Uint8Array, extra = "") =>
    add(`<< /Length ${data.length}${extra} >>\nstream\n`, data, "\nendstream");

  add(
    "<< /Type /Catalog /Pages 2 0 R /Lang ",
    str(doc.lang),
    " /ViewerPreferences << /DisplayDocTitle true >> >>",
  );
  // the page tree is written last, once the page object numbers are known
  add("");
  add("<< /Title ", str(doc.title), " /Producer (Ket) >>");

  const fonts = doc.fonts
    .map((f, i) => (f.gids.length > 1 ? `/F${i} ${ref(addFont(f, i))}` : ""))
    .filter(Boolean)
    .join(" ");
  function addFont(use: FontUse, i: number): number {
    const f = use.font;
    const em = (v: number) => num((v * 1000) / f.upem);
    const name = `KETAA${String.fromCharCode(65 + i)}+${f.name.replace(/[^A-Za-z0-9-]/g, "")}`;
    const file = f.subset(use.gids);
    const fileId = stream(file, ` /Length1 ${file.length}`);
    const descriptor = add(
      `<< /Type /FontDescriptor /FontName /${name} /Flags 32 /FontBBox [${f.bbox.map(em).join(" ")}] ` +
        `/ItalicAngle 0 /Ascent ${em(f.ascent)} /Descent ${em(f.descent)} /CapHeight ${em(f.capHeight)} ` +
        `/StemV 80 /FontFile2 ${ref(fileId)} >>`,
    );
    const widths = use.gids.map((g) => em(f.advance(g))).join(" ");
    const cid = add(
      `<< /Type /Font /Subtype /CIDFontType2 /BaseFont /${name} /CIDSystemInfo << /Registry (Adobe) ` +
        `/Ordering (Identity) /Supplement 0 >> /CIDToGIDMap /Identity /FontDescriptor ${ref(descriptor)} ` +
        `/W [0 [${widths}]] >>`,
    );
    const pairs = use.unicode();
    let map =
      "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n/CIDSystemInfo << /Registry (Adobe) " +
      "/Ordering (UCS) /Supplement 0 >> def\n/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n" +
      "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n";
    for (let p = 0; p < pairs.length; p += 100) {
      const chunk = pairs.slice(p, p + 100);
      map += `${chunk.length} beginbfchar\n${chunk.join("\n")}\nendbfchar\n`;
    }
    map += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend";
    return add(
      `<< /Type /Font /Subtype /Type0 /BaseFont /${name} /Encoding /Identity-H ` +
        `/DescendantFonts [${ref(cid)}] /ToUnicode ${ref(stream(map))} >>`,
    );
  }

  const kids = doc.pages.map((p) => {
    const content = stream(p.ops.join("\n"));
    const annots = p.links.map(
      (l) =>
        `<< /Type /Annot /Subtype /Link /Rect [${l.rect.map(num).join(" ")}] /Border [0 0 0] ` +
        `/A << /S /URI /URI (${l.url.replace(/[\\()]/g, "\\$&")}) >> >>`,
    );
    return add(
      `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${num(doc.width)} ${num(doc.height)}] ` +
        `/Resources << /Font << ${fonts} >> >> /Contents ${ref(content)}` +
        `${annots.length ? ` /Annots [${annots.join(" ")}]` : ""} >>`,
    );
  });
  objs[1] = [`<< /Type /Pages /Kids [${kids.map(ref).join(" ")}] /Count ${kids.length} >>`];

  const chunks: Uint8Array[] = [];
  let size = 0;
  const push = (c: string | Uint8Array) => {
    const b = typeof c === "string" ? latin1(c) : c;
    chunks.push(b);
    size += b.length;
  };
  // the second line marks the file as binary
  push("%PDF-1.7\n%\u00e2\u00e3\u00cf\u00d3\n");
  const offsets = objs.map((body, i) => {
    const at = size;
    push(`${i + 1} 0 obj\n`);
    body.forEach(push);
    push("\nendobj\n");
    return at;
  });
  const xref = size;
  push(`xref\n0 ${objs.length + 1}\n0000000000 65535 f \n`);
  for (const o of offsets) push(`${String(o).padStart(10, "0")} 00000 n \n`);
  push(
    `trailer\n<< /Size ${objs.length + 1} /Root 1 0 R /Info 3 0 R /ID [<${doc.id}> <${doc.id}>] >>\n` +
      `startxref\n${xref}\n%%EOF\n`,
  );
  const out = new Uint8Array(size);
  let at = 0;
  for (const c of chunks) {
    out.set(c, at);
    at += c.length;
  }
  return out;
}

function latin1(s: string): Uint8Array {
  const b = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) b[i] = s.charCodeAt(i);
  return b;
}
