// plan-types (01 §3.4): every ```ts block in docs/plan/*.md, except ```ts nocheck, must pass `tsc --strict --noEmit`
// against @ket/script-types. The plan's own `interface Register` block is the fixture env.d.ts (03 §7).
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";
import { fences, rel, run, walk } from "./lib.mjs";

const D_TS_MARK = "// @ket/script-types";

export function checkTypes(root, dts = join(root, "packages/script-types/index.d.ts")) {
  const errors = [];
  const tmp = mkdtempSync(join(tmpdir(), "plan-types-"));
  const origin = new Map(); // temp file -> { doc, line }
  const files = [dts];
  try {
    let n = 0;
    // the rest of docs/ is check-snippets.mjs (scripts/docs), which also knows browser and TSX blocks
    for (const doc of walk(join(root, "docs", "plan"), ".md")) {
      for (const b of fences(doc)) {
        if (b.info !== "ts") continue; // "ts nocheck <reason>" is skipped
        if (b.body.startsWith(D_TS_MARK)) {
          // the authoritative .d.ts block is checked as packages/script-types/index.d.ts; it must not drift
          if (b.body.trim() !== readFileSync(dts, "utf8").trim())
            errors.push(`${rel(root, doc)}:${b.line}: block differs from ${rel(root, dts)}`);
          continue;
        }
        const f = join(tmp, `block${n++}.ts`);
        writeFileSync(f, `${b.body}\nexport {};\n`); // module scope, so blocks do not share top-level names
        origin.set(resolve(f), { doc: rel(root, doc), line: b.line });
        files.push(f);
      }
    }
    const program = ts.createProgram(files, {
      strict: true,
      noEmit: true,
      target: ts.ScriptTarget.ES2023,
      module: ts.ModuleKind.ESNext,
      moduleResolution: ts.ModuleResolutionKind.Bundler,
      lib: ["lib.es2023.d.ts", "lib.webworker.d.ts"],
      types: [],
    });
    for (const d of ts.getPreEmitDiagnostics(program)) {
      const msg = ts.flattenDiagnosticMessageText(d.messageText, " ");
      const o = d.file && origin.get(resolve(d.file.fileName));
      if (o)
        errors.push(
          `${o.doc}:${o.line + d.file.getLineAndCharacterOfPosition(d.start).line}: TS${d.code} ${msg}`,
        );
      else errors.push(`${d.file ? rel(root, d.file.fileName) : "tsc"}: TS${d.code} ${msg}`);
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("plan-types", checkTypes(resolve(process.argv[2] ?? ".")));
