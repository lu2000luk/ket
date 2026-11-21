// hooks-dts (03 §6.1): every hook declared in packages/script-types/index.d.ts (a `get x(): HookPoint<C>` accessor
// reachable from a script global) is a family in packages/script-types/hooks.json and vice versa, with the same
// Script API path, ctx type and result type.
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";
import { run } from "./lib.mjs";

const stripArgs = (t) => t.replace(/<.*>$/s, "");

/** [{ api, ctx, result }] for every HookPoint accessor, api like `events.event().trigger`. */
export function dtsHooks(dts) {
  const program = ts.createProgram([dts], { strict: true, noEmit: true, types: [] });
  const checker = program.getTypeChecker();
  const out = [];
  const walk = (type, path, seen) => {
    if (seen.has(type) || seen.size > 6) return;
    const next = new Set(seen).add(type);
    for (const sym of type.getProperties()) {
      const decls = sym.declarations ?? [];
      const get = decls.find(ts.isGetAccessorDeclaration);
      const p = `${path}.${sym.name}`;
      if (
        get?.type &&
        ts.isTypeReferenceNode(get.type) &&
        get.type.typeName.getText() === "HookPoint"
      ) {
        const set = decls.find(ts.isSetAccessorDeclaration);
        const slot = set?.parameters[0]?.type;
        const r =
          slot && ts.isTypeReferenceNode(slot) ? slot.typeArguments?.[1]?.getText() : undefined;
        out.push({
          api: p,
          ctx: stripArgs(get.type.typeArguments[0].getText()),
          result: r ?? null,
        });
        continue;
      }
      const t = checker.getTypeOfSymbolAtLocation(sym, decls[0]);
      walk(t, p, next);
      for (const sig of t.getCallSignatures())
        walk(checker.getReturnTypeOfSignature(sig), `${p}()`, next);
    }
  };
  const src = program.getSourceFile(dts);
  src.forEachChild(function visit(n) {
    if (ts.isVariableDeclaration(n) && n.parent.flags & ts.NodeFlags.Const)
      walk(checker.getTypeAtLocation(n), n.name.getText(), new Set());
    n.forEachChild(visit);
  });
  return out;
}

export function checkHooks(root) {
  const errors = [];
  const fams = JSON.parse(
    readFileSync(join(root, "packages/script-types/hooks.json"), "utf8"),
  ).families;
  const json = new Map(fams.map((f) => [f.api.replace(/\([^)]*\)/g, "()"), f]));
  const dts = new Map(
    dtsHooks(join(root, "packages/script-types/index.d.ts")).map((h) => [h.api, h]),
  );
  for (const [api, h] of dts) {
    const f = json.get(api);
    if (!f) errors.push(`index.d.ts declares hook ${api}, missing from hooks.json`);
    else {
      if (f.ctx_schema !== h.ctx)
        errors.push(`${f.id}: ctx_schema ${f.ctx_schema}, index.d.ts has ${h.ctx}`);
      if (f.sync.result_schema !== h.result)
        errors.push(`${f.id}: result_schema ${f.sync.result_schema}, index.d.ts has ${h.result}`);
    }
  }
  for (const [api, f] of json)
    if (!dts.has(api)) errors.push(`hooks.json family ${f.id} (${api}) not in index.d.ts`);
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === "--list")
    for (const h of dtsHooks(resolve("packages/script-types/index.d.ts")))
      console.log(JSON.stringify(h));
  else run("hooks-dts", checkHooks(resolve(process.argv[2] ?? ".")));
}
