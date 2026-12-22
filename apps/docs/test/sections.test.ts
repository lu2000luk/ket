import { describe, expect, it } from "vitest";
import { DOCUMENT_MAX, later, splitSections } from "../app/content/sections.ts";

const section = (i: number, size: number) =>
  `<h2 id="s${i}">s${i}</h2>\n${later(`<p>${"x".repeat(size)}</p>`)}`;
const page = (n: number, size: number) =>
  Array.from({ length: n }, (_, i) => section(i, size)).join("\n");

describe("sections of large reference pages", () => {
  it("leaves pages that fit whole, without markers", () => {
    const s = splitSections(page(3, 100), "/docs", "reference/x");
    expect(s.short).toBeUndefined();
    expect(s.sections).toBeUndefined();
    expect(s.html).not.toContain("<!--");
  });

  it("moves the bodies past the limit to a file and puts them back in order", () => {
    const s = splitSections(page(20, 10_000), "/docs/v/1.2", "reference/hooks");
    const short = s.short ?? "";
    expect(Buffer.byteLength(short)).toBeLessThan(DOCUMENT_MAX + 1024);
    for (let i = 0; i < 20; i++) expect(short).toContain(`id="s${i}"`);
    expect(s.sections?.file).toMatch(/^_sections\/reference\/hooks\.[0-9a-f]{8}\.json$/);
    expect(short).toContain(`data-src="/docs/v/1.2/${s.sections?.file}"`);
    expect(short).toContain('href="/docs/v/1.2/reference/hooks.md"');
    const bodies = [...(s.sections?.bodies ?? [])];
    expect(short.match(/data-later/g)).toHaveLength(bodies.length);
    // what boot.js does
    expect(short.replace(/<div data-later.*?<\/div>/g, () => bodies.shift() ?? "")).toBe(s.html);
  });
});
