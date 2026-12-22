// error-fixes (#616): every error a person can see says why it happened and how to fix it. Every registered code
// (docs/reference/data/errors.json, from Ket.Error) has a meaning, a cause and a fix; every code server/lib raises is
// registered; the dashboard pages, docs (with anchors) and settings that fixes name exist; no CLI throws a bare Error.
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { rel, run, walk } from "./lib.mjs";

/** The GitHub heading slugs and explicit ids of a markdown file. */
function anchors(text) {
  const out = new Set([...text.matchAll(/<a (?:id|name)="([^"]+)"/g)].map((m) => m[1]));
  for (const [, h] of text.replace(/^```[\s\S]*?^```/gm, "").matchAll(/^#{1,6} (.+?)\s*$/gm))
    out.add(
      h
        .replace(/[`*]|\[([^\]]*)\]\([^)]*\)/g, "$1")
        .toLowerCase()
        .replace(/[^\p{L}\p{N}\s_-]/gu, "")
        .replace(/\s/g, "-"),
    );
  return out;
}

export async function checkErrors(root) {
  const errors = [];
  const json = (p) => JSON.parse(readFileSync(join(root, p), "utf8"));
  const list = json("docs/reference/data/errors.json").errors;
  const codes = new Set(list.map((e) => e.code));

  const client = existsSync(join(root, "packages/api-client/src/errors.ts"))
    ? (await import(pathToFileURL(resolve(root, "packages/api-client/src/errors.ts"))))
        .CLIENT_ERRORS
    : {};
  const entries = [
    ...list.map((e) => ({ ...e, at: e.code })),
    ...list.flatMap((e) =>
      (e.cases ?? []).map((c) => ({ meaning: "-", ...c, at: `${e.code} (${c.match[0]})` })),
    ),
    ...Object.entries(client).map(([at, e]) => ({ meaning: "-", ...e, at })),
  ];

  const tree = readFileSync(join(root, "apps/web/src/routeTree.gen.ts"), "utf8");
  const vars = new Set(json("docs/reference/data/config.json").vars.map((v) => v.name));
  for (const { at, meaning, cause, fix } of entries) {
    if (!meaning) errors.push(`${at}: no meaning (Ket.Error @meaning)`);
    if (!cause) errors.push(`${at}: no cause (Ket.Error.Fixes)`);
    if (!fix?.text) errors.push(`${at}: no fix (Ket.Error.Fixes)`);
    // an index route's fullPath ends with a slash
    if (fix?.page && !["", "/"].some((s) => tree.includes(`fullPath: '${fix.page.path}${s}'`)))
      errors.push(`${at}: the dashboard has no page ${fix.page.path}`);
    if (fix?.setting && !vars.has(fix.setting))
      errors.push(`${at}: ${fix.setting} is not a registered variable`);
    if (fix?.docs) {
      const [file, anchor] = fix.docs.split("#");
      const path = join(root, "docs", file);
      if (!existsSync(path)) errors.push(`${at}: no docs page docs/${file}`);
      else if (anchor && !anchors(readFileSync(path, "utf8")).has(anchor))
        errors.push(`${at}: docs/${file} has no heading #${anchor}`);
    }
  }

  // shortcut: literal codes only; a code built at run time answers by its status (Ket.Error.Fixes.by_status/1)
  for (const file of walk(join(root, "server/lib"), ".ex"))
    for (const [i, line] of readFileSync(file, "utf8").split("\n").entries())
      for (const m of line.matchAll(/(?:\bError\.new\(\s*|%(?:Ket\.)?Error\{\s*code: ):([a-z_]+)/g))
        if (!codes.has(m[1]))
          errors.push(
            `${rel(root, file)}:${i + 1}: :${m[1]} is not in Ket.Error's codes and Ket.Error.Fixes`,
          );

  // the CLIs' own errors carry a fix by type (CliError, SetupError); a bare Error at the top level has none
  for (const dir of ["packages/cli/src", "packages/setup-cli/src"]) {
    if (!existsSync(join(root, dir))) continue;
    for (const file of walk(join(root, dir), ".ts")) {
      const name = rel(root, file);
      // src/local builds and runs scripts: its errors are wrapped by the command that called it
      if (name.includes("/local/") || name.endsWith("bill-keys.ts")) continue;
      readFileSync(file, "utf8")
        .split("\n")
        .forEach((line, i) => {
          if (/throw new Error\(/.test(line))
            errors.push(`${name}:${i + 1}: throw a CliError or SetupError with its fix`);
        });
    }
  }
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("error-fixes", await checkErrors(resolve(process.argv[2] ?? ".")));
