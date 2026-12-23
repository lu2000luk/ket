import { readFileSync } from "node:fs";
import { deflateSync } from "node:zlib";
import { describe, expect, it } from "vitest";
import { type Block, type LegalInput, legalPdf } from "../src/legal.ts";
import { onePage } from "../src/page.ts";
import { Name, Pdf, type Ref, type Stream, UnreadablePdf } from "../src/read.ts";
import { pdfInfo, type StampInput, stampPdf } from "../src/stamp.ts";

const font = (name: string) => ({
  name,
  data: new Uint8Array(readFileSync(new URL(`../fonts/${name}.ttf`, import.meta.url))),
});
const FONTS = [font("Inter-Regular"), font("Inter-Bold")];
const HANDS = ["Flow", "Note", "Ink"].map((n) => font(`KetHand-${n}`));
const page = (blocks: Block[]): LegalInput => ({
  title: "Agreement",
  lang: "en",
  paper: "a4",
  footer: "x",
  id: "ab".repeat(16),
  blocks,
});
const latin = (b: Uint8Array) => Buffer.from(b).toString("latin1");
const bytes = (s: string) => new Uint8Array(Buffer.from(s, "latin1"));

const base = legalPdf(
  page([
    { t: "p", r: [{ s: "Between us" }] },
    { t: "p", r: [{ f: "signature", w: "party", l: "Customer" }] },
  ]),
  FONTS,
);
const input = (over: Partial<StampInput> = {}): StampInput => ({
  id: "cd".repeat(16),
  certificate: page([
    { t: "h", l: 1, r: [{ s: "Certificate of completion" }] },
    { t: "p", r: [{ f: "signature", w: "lgs_1", l: "Signature" }] },
  ]),
  marks: { lgs_1: { text: "Łucja Żak", hand: 2 } },
  stamps: [
    { ...base.fields[0], kind: "signature", text: "Łucja Żak", hand: 0, note: "Łucja Żak · lgs_1" },
    {
      page: 1,
      x: 300,
      y: 300,
      w: 180,
      h: 42,
      kind: "signature",
      strokes: [
        [
          [0, 0],
          [50, 40],
          [90, 5],
        ],
        [[9, 9]],
      ],
    },
  ],
  ...over,
});
const stamp = async (pdf: Uint8Array, over: Partial<StampInput> = {}) => {
  const out = await stampPdf(pdf, input(over), FONTS, HANDS);
  return { ...out, pdf: bytes(latin(pdf) + latin(out.update)) };
};
const contents = async (pdf: Uint8Array, no: number) => {
  const f = await Pdf.open(pdf);
  const c = (await f.pages())[no].dict.get("Contents") as Ref[] | Ref;
  const list = Array.isArray(c) ? c : [c];
  const streams = await Promise.all(list.map((r) => f.get(r)));
  return streams.map((s) => {
    const { at, dict } = s as Stream;
    return latin(pdf.subarray(at, at + (dict.get("Length") as number)));
  });
};

/** a file of the kind other programs write: objects packed in a stream, a cross-reference stream, a turned page */
function modern(over: { root?: string; extra?: string } = {}): Uint8Array {
  const packed = [
    `<< /Type /Catalog /Pages 2 0 R ${over.root ?? ""} >>`,
    "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 600 800] /CropBox [10 20 510 720] /Rotate 90 " +
      "/Resources << /Font << /F0 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
    "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Note (a \\(b\\) \\101) >>",
  ];
  let at = 0;
  const heads = packed.map((o, i) => {
    const h = `${i + 1} ${at}`;
    at += o.length + 1;
    return h;
  });
  const first = `${heads.join(" ")} `;
  const z = (s: string | Uint8Array) => latin(deflateSync(typeof s === "string" ? bytes(s) : s));
  let out = "%PDF-1.5\n";
  const off: number[] = [];
  const add = (n: number, dict: string, data: string) => {
    off[n] = out.length;
    out += `${n} 0 obj\n<< ${dict} /Length ${data.length} >>\nstream\r\n${data}\nendstream\nendobj\n`;
  };
  add(4, "", "BT /F0 12 Tf (hi) Tj ET");
  add(
    5,
    `/Type /ObjStm /N 3 /First ${first.length} /Filter /FlateDecode`,
    z(first + packed.join(" ")),
  );
  const row = (t: number, a: number, b: number) => [t, a >> 8, a & 255, b];
  const rows = [
    row(0, 0, 0),
    row(2, 5, 0),
    row(2, 5, 1),
    row(2, 5, 2),
    row(1, off[4], 0),
    row(1, off[5], 0),
    row(1, out.length, 0),
  ];
  // PNG "up" rows, as most writers do
  const up = rows.flatMap((r, i) => [2, ...r.map((v, c) => (v - (i ? rows[i - 1][c] : 0)) & 255)]);
  const xref = out.length;
  add(
    6,
    `/Type /XRef /Size 7 /Root 1 0 R /W [1 2 1] /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 4 >> ${over.extra ?? ""}`,
    z(Uint8Array.from(up)),
  );
  return bytes(`${out}startxref\n${xref}\n%%EOF`);
}

describe("one page", () => {
  it("leaves the page asked for, of its own size, with the boxes drawn over it", async () => {
    const two = await stamp(base.pdf);
    const all = await (await Pdf.open(two.pdf)).pages();
    const out = await onePage(two.pdf, 2, [{ x: 10, y: 20, w: 30, h: 40 }]);
    const pages = await (await Pdf.open(out)).pages();
    expect(pages.map((p) => [p.ref.n, p.box])).toEqual([[all[1].ref.n, all[1].box]]);
    const [first, ...rest] = await contents(out, 0);
    expect(first).toBe("q\n");
    expect(rest.at(-1)).toContain("10 20 30 40 re S");
    expect((await contents(await onePage(two.pdf, 2), 0)).join("")).not.toContain("re S");
    await expect(onePage(two.pdf, 9)).rejects.toThrow("no page 9");
  });

  it("keeps what the page inherits, in a file with a cross-reference stream", async () => {
    const [p] = await (
      await Pdf.open(await onePage(modern(), 1, [{ x: 1, y: 2, w: 3, h: 4 }]))
    ).pages();
    expect([p.box, p.rotate, p.resources.has("Font")]).toEqual([[10, 20, 500, 700], 90, true]);
  });
});

describe("stamp", () => {
  it("appends: the file that was signed stays the start of the signed file", async () => {
    const out = await stamp(base.pdf);
    expect(Buffer.compare(out.pdf.subarray(0, base.pdf.length), base.pdf)).toBe(0);
    expect(out.missing).toEqual([]);
    const pages = await (await Pdf.open(out.pdf)).pages();
    expect(pages.length).toBe(base.pages + 1);
    const c = await contents(out.pdf, 0);
    expect(c[0]).toBe("q\n");
    expect(c.at(-1)).toMatch(/\/Ket2 [\d.]+ Tf/);
    expect(c.at(-1)).toMatch(/ c\n.* l\n.* m\n.* l\nS/);
    expect((await contents(out.pdf, base.pages))[0]).toMatch(/\/Ket4 [\d.]+ Tf/);
    const again = await stamp(base.pdf);
    expect(Buffer.compare(again.pdf, out.pdf)).toBe(0);
  });

  it("every offset of the update points at its object", async () => {
    const pdf = latin((await stamp(base.pdf)).pdf);
    const at = Number(/startxref\n(\d+)\n%%EOF\n$/.exec(pdf)?.[1]);
    const table = pdf.slice(at, pdf.indexOf("trailer", at));
    let n = 0;
    let checked = 0;
    for (const line of table.split("\n").slice(1)) {
      const head = /^(\d+) \d+$/.exec(line);
      if (head) n = Number(head[1]);
      const row = /^(\d{10}) \d{5} n $/.exec(line);
      if (row) {
        expect(pdf.startsWith(`${n++} 0 obj\n`, Number(row[1]))).toBe(true);
        checked++;
      }
    }
    expect(checked).toBeGreaterThan(10);
  });

  it("reads object and cross-reference streams; boxes are on the page as it is seen", async () => {
    const pdf = modern();
    expect(await pdfInfo(pdf, "Ana 東", FONTS)).toEqual({
      pages: [{ w: 700, h: 500 }],
      missing: ["東"],
    });
    const out = await stamp(pdf);
    const file = await Pdf.open(out.pdf);
    expect(file.xrefStream).toBe(true);
    const [p, cert] = await file.pages();
    expect((p.resources.get("Font") as Map<string, unknown>).has("F0")).toBe(true);
    expect((await contents(out.pdf, 0)).at(-1)).toContain("0 1 -1 0 510 20 cm");
    expect([cert.rotate, cert.box]).toEqual([0, [0, 0, 595.28, 841.89]]);
    // a second signing round reads what the first one wrote
    expect((await (await Pdf.open((await stamp(out.pdf)).pdf)).pages()).length).toBe(3);
  });

  it("leaves room for a seal over the whole file but its digits", async () => {
    const seal = { name: "Acme (EU)", reason: "Completed", at: "D:20270102030405Z", size: 100 };
    for (const pdf of [base.pdf, modern()]) {
      const out = await stamp(pdf, { seal });
      const s = latin(out.pdf);
      const range =
        /\/ByteRange \[0 (\d{10}) (\d{10}) (\d{10})\]/.exec(s)?.slice(1).map(Number) ?? [];
      expect(s[range[0]]).toBe("<");
      expect(s[range[1] - 1]).toBe(">");
      expect(range[1] + range[2]).toBe(s.length);
      expect(out.contents).toEqual({ at: range[0] + 1, length: 200 });
      const root = (await (await Pdf.open(out.pdf)).catalog()).dict;
      const form = root.get("AcroForm") as Map<string, unknown>;
      expect(form.get("SigFlags")).toBe(3);
      expect((form.get("Fields") as unknown[]).length).toBe(1);
    }
  });

  it("draws characters no font has as ? and names them", async () => {
    const out = await stamp(base.pdf, {
      certificate: page([{ t: "p", r: [{ s: "東京 a" }] }]),
      stamps: [{ page: 1, x: 1, y: 1, w: 90, h: 20, kind: "text", text: "a京" }],
    });
    expect(out.missing.sort()).toEqual(["京", "東"].sort());
  });

  it("refuses what it cannot read, saying why", async () => {
    const bad = (pdf: Uint8Array, why: RegExp) =>
      expect(pdfInfo(pdf, "", FONTS)).rejects.toThrow(
        expect.toSatisfy((e) => e instanceof UnreadablePdf && why.test(e.message)),
      );
    await bad(base.pdf.slice(0, 3000), /cut off/);
    await bad(modern({ extra: "/Encrypt 9 0 R" }), /encrypted/);
    await bad(modern({ root: "/AcroForm << /XFA 9 0 R >>" }), /XFA/);
    await bad(bytes("%PDF-1.4\nstartxref\n9\n%%EOF"), /./);
    await bad(
      bytes(latin(base.pdf).replace("/Kids [", "/Kids [2 0 R ")),
      /damaged|not where|number is missing/,
    );
    await expect(
      stamp(base.pdf, { stamps: [{ page: 9, x: 1, y: 1, w: 9, h: 9, kind: "text", text: "a" }] }),
    ).rejects.toThrow(/no page 9/);
  });

  it("keeps the strings and names of the objects it rewrites", async () => {
    const pdf = await Pdf.open((await stamp(modern())).pdf);
    const [p] = await pdf.pages();
    expect(p.dict.get("Note")).toEqual({ hex: Buffer.from("a (b) A").toString("hex") });
    expect(p.dict.get("Type")).toEqual(new Name("Page"));
  });

  it("the hands have every letter the server lets a person type (`Ket.Legal.Envelopes`)", async () => {
    const all = (from: number, to: number) =>
      Array.from({ length: to - from + 1 }, (_, i) => String.fromCodePoint(from + i));
    const letters = [
      ...all(0x20, 0x7e),
      ...all(0xa0, 0x24f),
      ...all(0x370, 0x45f),
      ...all(0x1e00, 0x1fff),
      ..."–—‘’“”…",
    ]
      .filter((c) => /\p{Assigned}/u.test(c) && !/\p{Cf}/u.test(c))
      .join("");
    expect((await pdfInfo(base.pdf, letters, FONTS)).missing.join("")).toMatchInlineSnapshot(
      `"ŉǄͰͱͲͳͷϘϙϚϛϞϟϠϡϢϣϤϥϦϧϨϩϪϫϬϭϮϯϷϸϻẜ"`,
    );
  });
});
