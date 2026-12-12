// check:coverage (30 §16, #601): every Op, MCP tool, script global and util, hook, webhook event, env var and
// `bill.toml` key has its page or table row, a description and an example; schema fields without a description are
// counted against a ceiling. Exceptions live in coverage-allowlist.json, each group with its reason; `--update`
// rewrites the allowlist's lists to the current gaps (reasons kept), and a listed item that is now covered fails the
// check until it is removed, so the lists only shrink.
//   node scripts/check-coverage.mjs [--update]
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const readJson = (p) => (existsSync(p) ? JSON.parse(readFileSync(p, "utf8")) : null);
const read = (p) => (existsSync(p) ? readFileSync(p, "utf8") : "");
const glob = (pattern) =>
  new RegExp(`^${pattern.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`);

/** Counts schema fields (parameters, body, response; nested to depth 6) without a description. */
function undocumentedFields(op, schemas) {
  let total = 0;
  let missing = 0;
  const resolve = (s) => {
    const name = /\/([^/]+)$/.exec(s?.$ref ?? "")?.[1];
    return name && schemas[name] ? { ...schemas[name], ...s } : (s ?? {});
  };
  const walk = (s0, depth, seen) => {
    const s = resolve(s0);
    const ref = s0?.$ref ?? s0?.items?.$ref;
    if (depth > 6 || (ref && seen.has(ref))) return;
    const next = ref ? new Set([...seen, ref]) : seen;
    const target = s.type === "array" ? resolve(s.items) : s;
    for (const part of target.allOf ?? []) walk(part, depth, next);
    for (const v of Object.values(target.properties ?? {})) {
      total++;
      if (!(v.description || resolve(v).description)) missing++;
      walk(v, depth + 1, next);
    }
  };
  for (const p of op.parameters ?? []) {
    total++;
    if (!(p.description || p.schema?.description)) missing++;
  }
  walk(op.requestBody?.content?.["application/json"]?.schema, 0, new Set());
  const ok = op.responses?.["200"] ?? op.responses?.["201"];
  walk(ok?.content?.["application/json"]?.schema, 0, new Set());
  return { total, missing };
}

/** The coverage gaps of the repo at `root` against `allow`: `{gaps, problems, stats}`. */
export function coverage(root, allow) {
  const docs = join(root, "docs");
  const data = join(docs, "reference", "data");
  const gaps = { ops: [], script: [], other: [] };
  const problems = [];
  const stats = {};
  const routes = (allow.routes?.match ?? []).map(glob);

  // Ops and routes
  const spec = readJson(join(root, "server/priv/openapi/ket.json"));
  if (!spec) problems.push("server/priv/openapi/ket.json is missing");
  const schemas = spec?.components?.schemas ?? {};
  let fields = 0;
  let undocumented = 0;
  let ops = 0;
  for (const [, item] of Object.entries(spec?.paths ?? {}))
    for (const op of Object.values(item)) {
      const id = op.operationId;
      const tag = op.tags?.[0];
      if (!existsSync(join(docs, "reference/api", tag, `${id}.md`)))
        problems.push(`${id}: no page docs/reference/api/${tag}/${id}.md (run mix ket.docs.gen)`);
      if (routes.some((r) => r.test(id))) continue;
      ops++;
      if (!op.summary || !op.description) gaps.ops.push(`description:${id}`);
      if (!op["x-ket-examples"]?.length) gaps.ops.push(`example:${id}`);
      const ok = op.responses?.["200"] ?? op.responses?.["201"];
      if (!Object.keys(ok?.content?.["application/json"]?.examples ?? {}).length)
        gaps.ops.push(`response-example:${id}`);
      const f = undocumentedFields(op, schemas);
      fields += f.total;
      undocumented += f.missing;
    }
  stats.ops = ops;
  stats.fields = fields;
  stats.undocumented_fields = undocumented;

  // MCP tools
  const mcp = readJson(join(data, "mcp.json"));
  if (!mcp) problems.push("docs/reference/data/mcp.json is missing (run mix ket.docs.gen)");
  for (const t of mcp?.tools ?? []) {
    const set = t._meta?.["io.ket/toolset"];
    if (!read(join(docs, "reference/mcp", `${set}.md`)).includes(`### \`${t.name}\``))
      problems.push(`MCP tool ${t.name}: no section in docs/reference/mcp/${set}.md`);
    if (!t.description) gaps.other.push(`tool-description:${t.name}`);
  }
  stats.tools = mcp?.tools?.length ?? 0;

  // script globals and their members
  const api = readJson(join(data, "script-api.json"));
  if (!api) problems.push("docs/reference/data/script-api.json is missing (run pnpm docs:gen)");
  let members = 0;
  for (const g of api?.globals ?? []) {
    const iface = /^Ket\.(\w+)$/.exec(g.type ?? "")?.[1];
    if (!g.doc && !api.interfaces?.[iface]?.doc) gaps.script.push(`doc:${g.name}`);
    if (!g.examples.length) gaps.script.push(`example:${g.name}`);
    for (const m of g.members) {
      members++;
      if (!m.doc) gaps.script.push(`doc:${g.name}.${m.name}`);
      if (!m.examples.length) gaps.script.push(`example:${g.name}.${m.name}`);
    }
  }
  stats.script_globals = api?.globals?.length ?? 0;
  stats.script_members = members;

  // hooks
  const hooks = readJson(join(root, "packages/script-types/hooks.json"));
  const hooksMd = read(join(docs, "reference/hooks.md"));
  for (const f of hooks?.families ?? []) {
    if (!hooksMd.includes(`\`${f.id}`))
      problems.push(`hook ${f.id}: no row in docs/reference/hooks.md`);
    if (!f.fires) gaps.other.push(`hook-description:${f.id}`);
    if (api && !api.interfaces?.[f.ctx_schema]) gaps.other.push(`hook-ctx:${f.id}`);
  }
  stats.hooks = hooks?.families?.length ?? 0;
  stats.hooks_with_found_example = Object.keys(api?.hooks ?? {}).length;

  // webhook events
  const wh = readJson(join(data, "webhook-events.json"));
  const whMd = read(join(docs, "reference/webhook-events.md"));
  for (const e of wh?.events ?? []) {
    if (!whMd.includes(`\`${e.type}\``))
      problems.push(`webhook event ${e.type}: not in webhook-events.md`);
    if (!e.description) gaps.other.push(`event-description:${e.type}`);
    if (e.example == null) gaps.other.push(`event-example:${e.type}`);
  }
  stats.webhook_events = wh?.events?.length ?? 0;

  // env vars
  const config = readJson(join(data, "config.json"));
  const envMd = read(join(docs, "reference/env-vars.md"));
  for (const v of config?.vars ?? []) {
    if (!envMd.includes(`\`${v.name}\``))
      problems.push(`${v.name}: no row in docs/reference/env-vars.md`);
    if (!v.meaning) gaps.other.push(`env:${v.name}`);
  }
  stats.env_vars = config?.vars?.length ?? 0;

  // bill.toml keys
  const bill = readJson(join(data, "bill.json"));
  const billMd = read(join(docs, "reference/bill-toml.md"));
  for (const k of bill?.keys ?? []) {
    if (!billMd.includes(`\`${k.key}\``))
      problems.push(`bill [${k.table}] ${k.key}: no row in bill-toml.md`);
    if (!k.text) gaps.other.push(`bill:${k.table}.${k.key}`);
  }
  stats.bill_keys = bill?.keys?.length ?? 0;

  for (const [group, list] of Object.entries(gaps)) {
    const allowed = new Set(allow[group]?.ids ?? []);
    for (const id of list)
      if (!allowed.has(id)) problems.push(`${group}: ${id} lacks a description or example`);
    const now = new Set(list);
    for (const id of allowed)
      if (!now.has(id))
        problems.push(`${group}: ${id} is covered now: remove it from coverage-allowlist.json`);
  }
  const max = allow.fields?.max_undocumented ?? 0;
  if (undocumented > max)
    problems.push(`${undocumented} schema fields lack a description, over the ceiling ${max}`);
  return { gaps, problems, stats };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const app = resolve(fileURLToPath(new URL("..", import.meta.url)));
  const root = resolve(app, "../..");
  const file = join(app, "coverage-allowlist.json");
  const allow = readJson(file) ?? {};
  const { gaps, problems, stats } = coverage(root, allow);
  if (process.argv.includes("--update")) {
    for (const [group, list] of Object.entries(gaps))
      allow[group] = { ...allow[group], ids: [...list].sort() };
    allow.fields = { ...allow.fields, max_undocumented: stats.undocumented_fields };
    writeFileSync(file, `${JSON.stringify(allow, null, 2)}\n`);
    console.log("coverage-allowlist.json updated");
  } else {
    const pct = stats.fields
      ? (100 * (1 - stats.undocumented_fields / stats.fields)).toFixed(1)
      : "100";
    console.log(`coverage: ${JSON.stringify(stats)}; field descriptions ${pct} %`);
    if (problems.length) {
      console.error(problems.join("\n"));
      console.error(`check:coverage: ${problems.length} problem(s)`);
      process.exit(1);
    }
  }
}
