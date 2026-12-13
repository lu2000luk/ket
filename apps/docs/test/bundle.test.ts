import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { gunzipSync } from "node:zlib";
import { afterAll, describe, expect, it } from "vitest";
import { buildBundle, bundleVersion, MAX_FILE, tar, writeBundle } from "../app/content/bundle.ts";

const dir = mkdtempSync(join(tmpdir(), "ket-bundle-"));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

const put = (rel: string, body: string | Buffer) => {
  mkdirSync(dirname(join(dir, "docs", rel)), { recursive: true });
  writeFileSync(join(dir, "docs", rel), body);
};

// ustar entries back: [name, size, type]
function entries(archive: Buffer): [string, number, string][] {
  const out: [string, number, string][] = [];
  for (let at = 0; at + 512 <= archive.length; ) {
    const h = archive.subarray(at, at + 512);
    if (h.every((b) => b === 0)) break;
    const str = (from: number, len: number) =>
      h
        .subarray(from, from + len)
        .toString("utf8")
        .replace(/\0.*$/s, "");
    const name = str(0, 100);
    const prefix = str(345, 155);
    const size = Number.parseInt(str(124, 12), 8);
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += i >= 148 && i < 156 ? 32 : h[i];
    expect(Number.parseInt(str(148, 8), 8)).toBe(sum);
    expect(str(257, 6)).toBe("ustar");
    out.push([prefix ? `${prefix}/${name}` : name, size, str(156, 1)]);
    at += 512 + Math.ceil(size / 512) * 512;
  }
  return out;
}

describe("docs bundles (30 §14.3)", () => {
  put("README.md", "# Docs\n");
  put("guides/a.md", "# A\n");
  put("reference/data/ops.json", "{}");
  put("plan/30-docs-site.md", "# plan\n");
  put("spikes/x.md", "# spike\n");
  put("guides/img.png", "png");
  put("guides/big.md", Buffer.alloc(MAX_FILE + 1, 97));
  const long = `reference/api/${"t".repeat(60)}/${"o".repeat(70)}.md`;
  put(long, "# long\n");

  it("holds the docs files, the site's llms.txt, nothing else", () => {
    const b = buildBundle({
      docsDir: join(dir, "docs"),
      version: "1.2",
      commit: "abc",
      builtAt: "2026-12-11T00:00:00.000Z",
      extra: { "llms.txt": "# Ket\n" },
    });
    const names = entries(gunzipSync(b.gz)).map(([n, , t]) => {
      expect(t).toBe("0");
      return n;
    });
    expect(names).toEqual([
      "README.md",
      "guides/a.md",
      "llms.txt",
      long,
      "reference/data/ops.json",
    ]);
    expect(b.skipped).toEqual(["guides/big.md"]);
    expect(b.entry).toMatchObject({ version: "1.2", commit: "abc", files: 5, bytes: b.gz.length });
    expect(b.entry.sha256).toMatch(/^[0-9a-f]{64}$/);
  });

  it("is deterministic and merges index.json per version", () => {
    const one = buildBundle({ docsDir: join(dir, "docs"), version: "1.2", commit: "abc" });
    const two = buildBundle({ docsDir: join(dir, "docs"), version: "1.2", commit: "abc" });
    expect(two.entry.sha256).toBe(one.entry.sha256);

    const out = join(dir, "out");
    writeBundle(out, one);
    writeBundle(out, buildBundle({ docsDir: join(dir, "docs"), version: "1.3", commit: "def" }));
    writeBundle(out, one);
    const index = JSON.parse(readFileSync(join(out, "index.json"), "utf8"));
    expect(index.map((e: { version: string }) => e.version)).toEqual(["1.3", "1.2"]);
    expect(readFileSync(join(out, "ket-docs-1.2.tar.gz")).equals(one.gz)).toBe(true);
  });

  it("pads files to 512-byte blocks and ends with two zero blocks", () => {
    const t = tar([["a.md", Buffer.from("x")]]);
    expect(t.length).toBe(512 + 512 + 1024);
    expect(entries(t)).toEqual([["a.md", 1, "0"]]);
  });

  it("takes the release line from DOCS_BUNDLE_VERSION or server/mix.exs", () => {
    mkdirSync(join(dir, "server"), { recursive: true });
    writeFileSync(join(dir, "server", "mix.exs"), 'project do\n  [app: :ket, version: "2.7.1"]\n');
    expect(bundleVersion(dir, {})).toBe("2.7");
    expect(bundleVersion(dir, { DOCS_BUNDLE_VERSION: "3.0" })).toBe("3.0");
  });
});
