// What the dashboard's field placer (plan 22 §14.5) reads of an uploaded PDF, in the browser: its pages, and one of
// them alone, so that a viewer with no way to say where it drew a page still draws it at a known place.
import { concat, latin1, num } from "./pdf.ts";
import { type Dict, Name, type Obj, Pdf, Ref, serialize } from "./read.ts";
import { upright, xref } from "./stamp.ts";

export { Pdf };

/** The file with only page `no` (from 1) left in its list of pages, and the outlines of `boxes` drawn on it. */
export async function onePage(
  pdf: Uint8Array,
  no: number,
  boxes: { x: number; y: number; w: number; h: number }[] = [],
): Promise<Uint8Array> {
  const src = await Pdf.open(pdf);
  const page = (await src.pages())[no - 1];
  if (!page) throw new TypeError(`the file has no page ${no}`);
  const root = await src.catalog();
  const top = root.dict.get("Pages") as Ref;
  const [x, y, w, h] = page.box;
  const box = [x, y, x + w, y + h];
  const own: Dict = new Map([
    ...page.dict,
    ["Parent", top],
    ["Resources", page.resources],
    ["MediaBox", box],
    ["CropBox", box],
    ["Rotate", page.rotate],
  ] as [string, Obj][]);
  // a page to open at, or a script, has no use here
  const catalog: Dict = new Map(root.dict);
  for (const k of ["OpenAction", "AA", "Names", "Outlines", "PageMode"]) catalog.delete(k);
  const objs = [
    { ...root.ref, body: serialize(catalog) },
    {
      ...top,
      body: serialize(
        new Map<string, Obj>([
          ["Type", new Name("Pages")],
          ["Kids", [page.ref]],
          ["Count", 1],
        ]),
      ),
    },
  ];
  if (boxes.length) {
    const old = await src.get(page.dict.get("Contents"));
    const before = Array.isArray(old) ? old : old ? [page.dict.get("Contents") as Obj] : [];
    const lines = boxes.map((b) => `${[b.x, b.y, b.w, b.h].map(num).join(" ")} re S`);
    const over = ["\nQ q", upright(page), "0.1 0.35 0.9 RG 1.5 w", ...lines, "Q"].join("\n");
    ["q\n", over].forEach((s, i) => {
      const body = `<< /Length ${s.length} >>\nstream\n${s}\nendstream`;
      objs.push({ n: src.size + i, g: 0, body });
    });
    own.set("Contents", [new Ref(src.size, 0), ...before, new Ref(src.size + 1, 0)]);
  }
  objs.push({ ...page.ref, body: serialize(own) });

  let at = pdf.length + 1;
  const entries: { n: number; g: number; off: number }[] = [];
  const parts = [pdf, latin1("\n")];
  for (const { n, g, body } of objs) {
    const b = latin1(`${n} ${g} obj\n${body}\nendobj\n`);
    entries.push({ n, g, off: at });
    parts.push(b);
    at += b.length;
  }
  parts.push(latin1(xref(src, entries, at, src.size + (boxes.length ? 2 : 0), "0".repeat(32))));
  return concat(parts);
}
