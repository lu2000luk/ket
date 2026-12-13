// The docs recipes (docs/recipes/<slug>/README.md) carry their script in a ```ts title=script.ts block; the
// owner-examples job runs that block, so the code the docs show is the code that is tested.
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const RECIPES = fileURLToPath(new URL("../../../docs/recipes/", import.meta.url));
const BLOCK = /^```ts title=script\.ts\r?\n([\s\S]*?)^```\s*$/m;
let dir: string | undefined;

/** Slugs of the recipes that have a script block. */
export function recipeSlugs(): string[] {
  return readdirSync(RECIPES, { withFileTypes: true })
    .filter((d) => d.isDirectory() && BLOCK.test(readMd(d.name)))
    .map((d) => d.name)
    .sort();
}

/** Writes the recipe's script block to a temp file and returns its path. */
export function recipeScript(slug: string): string {
  const m = BLOCK.exec(readMd(slug));
  if (!m) throw new Error(`docs/recipes/${slug}/README.md has no \`\`\`ts title=script.ts block`);
  if (!dir) {
    const d = mkdtempSync(join(tmpdir(), "ket-recipes-"));
    process.on("exit", () => rmSync(d, { recursive: true, force: true }));
    dir = d;
  }
  const file = join(dir, `${slug}.ts`);
  writeFileSync(file, m[1]);
  return file;
}

function readMd(slug: string): string {
  try {
    return readFileSync(join(RECIPES, slug, "README.md"), "utf8");
  } catch {
    return "";
  }
}
