// plan-registry (01 §3.4): id prefixes, KET_* env vars and permission resources used in docs/plan must be
// registered in 01 §4.2 / §10.4 / §4.5; hook ids must exist in hooks.json.
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { rel, run, walk } from "./lib.mjs";

// Not Ket ids: third-party token prefixes mentioned in plans.
const EXTERNAL_PREFIXES = new Set(["ghp"]);
const ACTIONS = "read|write|delete|deploy|admin";

const section = (text, start, end) => {
  const a = text.indexOf(start);
  const b = text.indexOf(end, a);
  if (a < 0 || b < 0)
    throw new Error(`01-architecture.md: cannot find sections "${start}" .. "${end}"`);
  return text.slice(a, b);
};

export function checkRegistry(root) {
  const errors = [];
  const dir = join(root, "docs/plan");
  const arch = readFileSync(join(dir, "01-architecture.md"), "utf8");

  const prefixes = new Set(
    [...section(arch, "### 4.2 ", "### 4.3 ").matchAll(/\| `([a-z]{2,8})` \|/g)].map((m) => m[1]),
  );
  const envVars = new Set(section(arch, "### 10.4 ", "\n## 11").match(/KET_[A-Z0-9_]*[A-Z0-9]/g));
  const resources = new Set(
    [
      ...section(arch, "- Registered permission resources", "- Built-in org roles").matchAll(
        /`([a-z_]+)`/g,
      ),
    ].map((m) => m[1]),
  );
  const specials = new Set(
    [...section(arch, "plus specials", "Without `pii:read`").matchAll(/`([a-z_]+:[a-z_]+)`/g)].map(
      (m) => m[1],
    ),
  );
  if (!prefixes.size || !envVars.size || !resources.size)
    errors.push("01-architecture.md: a registry parsed empty");

  // Drift already in the plans, listed so CI is green today and fails on anything new; fix the plan, then delete the line.
  const baseline = new Set(
    readFileSync(join(root, "scripts/ci/plan-registry.baseline.txt"), "utf8")
      .split(/\r?\n/)
      .filter((l) => l && !l.startsWith("#")),
  );
  const seen = new Set();
  const once = (key, msg) => {
    if (seen.has(key)) return;
    seen.add(key);
    if (!baseline.has(key)) errors.push(msg);
  };
  for (const file of walk(dir, ".md")) {
    const text = readFileSync(file, "utf8");
    const at = (i) => `${rel(root, file)}:${text.slice(0, i).split("\n").length}`;
    for (const m of text.matchAll(/`([^`\n]+)`/g)) {
      const span = m[1];
      const p = /^([a-z]{2,4})_(?:$|<|…|\.\.\.|[0-9A-Z])/.exec(span)?.[1];
      if (p && p !== "ket" && !prefixes.has(p) && !EXTERNAL_PREFIXES.has(p))
        once(`p:${p}`, `${at(m.index)}: id prefix \`${p}_\` not registered in 01 §4.2`);
      const r = new RegExp(`^([a-z_]+):(?:${ACTIONS})$`).exec(span)?.[1];
      if (r && !resources.has(r) && !specials.has(span))
        once(`r:${r}`, `${at(m.index)}: permission resource \`${r}\` not registered in 01 §4.5`);
    }
    for (const m of text.matchAll(/\bKET_[A-Z0-9_]*[A-Z0-9]\b/g)) {
      if (!envVars.has(m[0]))
        once(`e:${m[0]}`, `${at(m.index)}: env var ${m[0]} not registered in 01 §10.4`);
    }
  }

  for (const k of baseline)
    if (!seen.has(k))
      errors.push(`plan-registry.baseline.txt: ${k} no longer occurs; delete the line`);

  const hooks = join(root, "packages/script-types/hooks.json");
  if (existsSync(hooks))
    errors.push(
      "packages/script-types/hooks.json exists: implement the hook-id check in plan-registry.mjs (format defined by roadmap #54)",
    );
  else
    console.log(
      "plan-registry: packages/script-types/hooks.json not generated yet (roadmap #54); hook-id check passes vacuously",
    );
  return errors;
}

if (process.argv[1] === fileURLToPath(import.meta.url))
  run("plan-registry", checkRegistry(resolve(process.argv[2] ?? ".")));
