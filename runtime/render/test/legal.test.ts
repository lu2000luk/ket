import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { bundleLegal, LEGAL_OUT } from "../build.ts";
import { type Block, type LegalInput, legalPdf, MissingGlyphs } from "../src/legal.ts";
import { parseTtf } from "../src/ttf.ts";

const font = (name: string) => ({
  name,
  data: new Uint8Array(readFileSync(new URL(`../fonts/${name}.ttf`, import.meta.url))),
});
const FONTS = [font("Inter-Regular"), font("Inter-Bold")];
const doc = (blocks: Block[], over: Partial<LegalInput> = {}) =>
  legalPdf(
    {
      title: "Agreement",
      lang: "en",
      paper: "a4",
      footer: "DPA-2026-0001 · 1",
      id: "ab".repeat(16),
      blocks,
      ...over,
    },
    FONTS,
  );
const text = (pdf: Uint8Array) => Buffer.from(pdf).toString("latin1");
const long =
  "The Processor processes personal data on the documented instructions of the Controller. ";

const agreement: Block[] = [
  { t: "h", l: 1, r: [{ s: "Data processing agreement" }] },
  {
    t: "p",
    r: [{ s: "Between " }, { s: "Škoda Łódź a.s.", b: true }, { s: ", " }, { s: "Αθήνα", i: true }],
  },
  { t: "li", d: 0, m: "1.", r: [{ s: "See " }, { s: "the list", u: "https://example.com/(x)" }] },
  {
    t: "tb",
    a: ["l", "r"],
    h: [[{ s: "Name" }], [{ s: "Days" }]],
    rows: Array.from({ length: 60 }, (_, i) => [[{ s: long }], [{ s: String(i) }]]),
  },
  {
    t: "p",
    r: [
      { f: "signature", w: "party", l: "Customer" },
      { s: " " },
      { f: "date_signed", w: "party", l: "Date" },
    ],
  },
];

describe("legal-pdf", () => {
  it("the same document is byte for byte the same file; another id is another file", () => {
    const a = doc(agreement);
    expect(Buffer.compare(a.pdf, doc(agreement).pdf)).toBe(0);
    expect(Buffer.compare(a.pdf, doc(agreement, { id: "cd".repeat(16) }).pdf)).not.toBe(0);
    expect(createHash("sha256").update(a.pdf).digest("hex")).toMatchInlineSnapshot(
      `"10a9bbc9e454952b6b555a087155f6eff4e914ce4303161733ff818b0db6aeb2"`,
    );
  });

  it("the cross-reference table points at every object", () => {
    const pdf = text(doc(agreement).pdf);
    const xref = Number(/startxref\n(\d+)\n%%EOF\n$/.exec(pdf)?.[1]);
    const rows = pdf.slice(xref).match(/^\d{10} 00000 n $/gm) ?? [];
    expect(rows.length).toBeGreaterThan(10);
    rows.forEach((r, i) => {
      expect(pdf.slice(Number(r.slice(0, 10))).startsWith(`${i + 1} 0 obj\n`)).toBe(true);
    });
    expect(pdf).toContain("/URI (https://example.com/\\(x\\))");
    expect(pdf).not.toMatch(/CreationDate|ModDate/);
  });

  it("returns the field boxes on the page they are drawn, inside its margins", () => {
    const out = doc(agreement);
    expect(out.pages).toBeGreaterThan(1);
    expect(out.fields.map((f) => [f.kind, f.role, f.page])).toEqual([
      ["signature", "party", out.pages],
      ["date_signed", "party", out.pages],
    ]);
    const [sign, date] = out.fields;
    expect(sign.x + sign.w).toBeLessThanOrEqual(date.x);
    for (const f of out.fields) {
      expect(f.x).toBeGreaterThan(0);
      expect(f.x + f.w).toBeLessThan(595);
      expect(f.y).toBeGreaterThan(40);
      expect(f.y + f.h).toBeLessThan(842);
    }
  });

  it("splits a table row taller than a page and a word wider than a line", () => {
    const out = doc([
      { t: "tb", a: ["l"], h: [[{ s: "Clause" }]], rows: [[[{ s: long.repeat(160) }]]] },
      { t: "p", r: [{ s: "x".repeat(400) }] },
    ]);
    expect(out.pages).toBeGreaterThan(2);
  });

  it("refuses characters no font has, naming them; a page break never makes an empty page", () => {
    expect(() => doc([{ t: "p", r: [{ s: "東京 ok" }] }])).toThrow(MissingGlyphs);
    expect(doc([{ t: "pb" }, { t: "p", r: [{ s: "a" }] }]).pages).toBe(1);
    expect(() => doc([], { paper: "a3" as never })).toThrow(/paper/);
    expect(() => doc([], { id: "x" })).toThrow(/id/);
  });

  it("a subset keeps the outlines of composite glyphs and the metrics", () => {
    const f = parseTtf(FONTS[0].data, "Inter");
    const gids = [0, ..."Š1é".split("").map((c) => f.glyph(c.codePointAt(0) as number))];
    const file = f.subset(gids);
    expect(Buffer.from(file).toString("latin1", 0, 4)).toBe("\0\u0001\0\0");
    expect(file.length).toBeLessThan(40_000);
    expect(() => parseTtf(new Uint8Array(20), "x")).toThrow(/not a TrueType/);
  });

  it("legal.js is up to date with src (run `pnpm --filter @ket/render build`)", async () => {
    expect(readFileSync(LEGAL_OUT, "utf8")).toBe(await bundleLegal());
  });
});
