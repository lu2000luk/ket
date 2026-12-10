// Railway GraphQL schema snapshot (27 §25): introspects the public API (no token needed) or reads a saved
// introspection answer, keeps the root fields plan 27 uses and the types they reach (input types fully, object types
// three levels deep), and writes server/priv/railway/schema.json in a compact form (`Ket.Railway.GQL` reads it):
//   node scripts/railway-schema.mjs [introspection.json]
// A build row that needs a root field or type the snapshot lacks adds it to ROOTS (or raises DEPTH) and re-runs this.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const URL = "https://backboard.railway.com/graphql/v2";
const DEPTH = 3;
const ROOTS = {
  Query: `projectToken me projects project environment metrics httpLogs httpMetrics httpDurationMetrics
    httpMetricsGroupedByStatus tracingStatus traces trace railqlQuery deployments deployment deploymentEvents
    deploymentLogs buildLogs environmentLogs serviceInstance regions usage estimatedUsage volumeInstance
    notificationRules dnsQueryLogs networkFlowLogs`,
  Mutation: `serviceInstanceUpdate serviceInstanceDeploy serviceInstanceRedeploy serviceInstanceLimitsUpdate
    environmentStageChanges environmentPatchCommit deploymentRestart deploymentRollback notificationRuleCreate
    variableUpsert projectTokenCreate bucketCreate templateDeployV2 templatePublish serviceCreate`,
  Subscription: "httpLogs deploymentLogs environmentLogs",
};
const QUERY = `query { __schema { types { name kind
  fields(includeDeprecated: true) { name args { name type { ...T } } type { ...T } }
  inputFields { name type { ...T } } enumValues(includeDeprecated: true) { name } possibleTypes { name } } } }
fragment T on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name } } } } }`;

const ref = (t) =>
  t.kind === "NON_NULL" ? `${ref(t.ofType)}!` : t.kind === "LIST" ? `[${ref(t.ofType)}]` : t.name;
const base = (t) => (t.ofType ? base(t.ofType) : t.name);

async function introspect(file) {
  if (file) return JSON.parse(readFileSync(file, "utf8"));
  const res = await fetch(URL, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ query: QUERY }),
  });
  if (!res.ok) throw new Error(`introspection failed: HTTP ${res.status}`);
  return res.json();
}

const answer = await introspect(process.argv[2]);
const all = Object.fromEntries(answer.data.__schema.types.map((t) => [t.name, t]));
const keep = new Map();
const queue = [];

for (const [root, names] of Object.entries(ROOTS)) {
  const wanted = names.split(/\s+/).filter(Boolean);
  const fields = all[root].fields.filter((f) => wanted.includes(f.name));
  const missing = wanted.filter((n) => !fields.some((f) => f.name === n));
  if (missing.length) throw new Error(`${root} lacks ${missing.join(", ")}`);
  keep.set(root, { ...all[root], fields });
  for (const f of fields) {
    queue.push([base(f.type), 0]);
    for (const a of f.args) queue.push([base(a.type), -1]);
  }
}

// depth -1: reached through an argument (input types are kept whole)
while (queue.length) {
  const [name, depth] = queue.shift();
  const t = all[name];
  if (keep.has(name) || !t) continue;
  if (t.kind === "OBJECT" && depth >= DEPTH) continue;
  keep.set(name, t);
  for (const f of t.inputFields ?? []) queue.push([base(f.type), -1]);
  // a union's members (RailQL results) sit at the union's own depth
  for (const m of t.possibleTypes ?? []) queue.push([m.name, depth]);
  for (const f of t.fields ?? []) {
    queue.push([base(f.type), depth < 0 ? 0 : depth + 1]);
    for (const a of f.args) queue.push([base(a.type), -1]);
  }
}

const compact = (t) => {
  const out = { kind: t.kind };
  if (t.fields)
    out.fields = Object.fromEntries(
      t.fields.map((f) => [
        f.name,
        { type: ref(f.type), args: Object.fromEntries(f.args.map((a) => [a.name, ref(a.type)])) },
      ]),
    );
  if (t.inputFields)
    out.inputFields = Object.fromEntries(t.inputFields.map((f) => [f.name, ref(f.type)]));
  if (t.enumValues) out.enumValues = t.enumValues.map((e) => e.name);
  if (t.possibleTypes) out.possibleTypes = t.possibleTypes.map((m) => m.name).sort();
  return out;
};

const names = [...keep.keys()].sort();
const lines = names.map(
  (n, i) =>
    `    ${JSON.stringify(n)}: ${JSON.stringify(compact(keep.get(n)))}${i < names.length - 1 ? "," : ""}`,
);
const text = `{\n  "source": ${JSON.stringify(URL)},\n  "introspected_on": ${JSON.stringify(new Date().toISOString().slice(0, 10))},\n  "depth": ${DEPTH},\n  "types": {\n${lines.join("\n")}\n  }\n}\n`;
const out = join(dirname(fileURLToPath(import.meta.url)), "../server/priv/railway/schema.json");
writeFileSync(out, text);
console.log(`${out}: ${names.length} types`);
