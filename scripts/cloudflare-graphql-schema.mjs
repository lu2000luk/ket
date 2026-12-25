// Cloudflare GraphQL Analytics schema snapshot (28 §15, §24): writes server/priv/cloudflare/graphql_schema.json, the
// types `Ket.Cloudflare.Queries` uses in the compact form `Ket.Railway.GQL.validate/2` reads. Introspection needs a
// token (Account Analytics: Read), or a saved `{data: {<alias>: __type}}` answer:
//   CLOUDFLARE_API_TOKEN=... node scripts/cloudflare-graphql-schema.mjs
//   node scripts/cloudflare-graphql-schema.mjs answer.json [YYYY-MM-DD]
// Types the answer lacks keep the hand-written form of TYPES (from Cloudflare's docs) and are listed in
// `not_introspected`; a new query adds its types there.
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const URL = "https://api.cloudflare.com/client/v4/graphql";
const o = (fields) => ({
  kind: "OBJECT",
  fields: Object.fromEntries(
    Object.entries(fields).map(([k, v]) => [k, typeof v === "string" ? { type: v, args: {} } : v]),
  ),
});
const input = (inputFields) => ({ kind: "INPUT_OBJECT", inputFields });
const node = (type, filter) => ({ type: `[${type}!]!`, args: { filter, limit: "uint64" } });
const range = { datetime_geq: "Time", datetime_lt: "Time", datetime_leq: "Time" };

const TYPES = {
  Query: o({ viewer: "viewer!" }),
  viewer: o({
    accounts: node("account", "AccountFilter_InputObject"),
    zones: node("zone", "ZoneFilter_InputObject"),
  }),
  AccountFilter_InputObject: input({ accountTag: "string", accountTag_in: "[string!]" }),
  ZoneFilter_InputObject: input({ zoneTag: "string", zoneTag_in: "[string!]" }),
  account: o({
    accountTag: "string!",
    workersInvocationsAdaptive: node(
      "AccountWorkersInvocationsAdaptive",
      "AccountWorkersInvocationsAdaptiveFilter_InputObject",
    ),
    queueBacklogAdaptiveGroups: node(
      "AccountQueueBacklogAdaptiveGroups",
      "AccountQueueBacklogAdaptiveGroupsFilter_InputObject",
    ),
    queueMessageOperationsAdaptiveGroups: node(
      "AccountQueueMessageOperationsAdaptiveGroups",
      "AccountQueueMessageOperationsAdaptiveGroupsFilter_InputObject",
    ),
  }),
  zone: o({
    zoneTag: "string!",
    httpRequestsAdaptiveGroups: node(
      "ZoneHttpRequestsAdaptiveGroups",
      "ZoneHttpRequestsAdaptiveGroupsFilter_InputObject",
    ),
  }),
  AccountWorkersInvocationsAdaptive: o({}),
  AccountWorkersInvocationsAdaptiveDimensions: o({}),
  AccountWorkersInvocationsAdaptiveQuantiles: o({}),
  AccountWorkersInvocationsAdaptiveFilter_InputObject: input({}),
  AccountWorkersInvocationsAdaptiveSum: o({
    clientDisconnects: "uint64!",
    cpuTimeUs: "uint64!",
    duration: "float64!",
    errors: "uint64!",
    requestDuration: "uint64!",
    requests: "uint64!",
    responseBodySize: "uint64!",
    subrequests: "uint64!",
    wallTime: "uint64!",
  }),
  // https://developers.cloudflare.com/queues/observability/metrics/
  AccountQueueBacklogAdaptiveGroups: o({ avg: "AccountQueueBacklogAdaptiveGroupsAvg" }),
  AccountQueueBacklogAdaptiveGroupsAvg: o({ bytes: "float64!", messages: "float64!" }),
  AccountQueueBacklogAdaptiveGroupsFilter_InputObject: input({ ...range, queueId: "string" }),
  AccountQueueMessageOperationsAdaptiveGroups: o({
    avg: "AccountQueueMessageOperationsAdaptiveGroupsAvg",
    count: "uint64!",
  }),
  AccountQueueMessageOperationsAdaptiveGroupsAvg: o({ retryCount: "float64!" }),
  AccountQueueMessageOperationsAdaptiveGroupsFilter_InputObject: input({
    ...range,
    queueId: "string",
  }),
  ZoneHttpRequestsAdaptiveGroups: o({
    count: "uint64!",
    dimensions: "ZoneHttpRequestsAdaptiveGroupsDimensions",
  }),
  ZoneHttpRequestsAdaptiveGroupsDimensions: o({
    datetimeMinute: "Time!",
    datetimeHour: "Time!",
    edgeResponseStatus: "uint16!",
    requestSource: "string!",
  }),
  ZoneHttpRequestsAdaptiveGroupsFilter_InputObject: input({
    ...range,
    edgeResponseStatus: "uint16",
    requestSource: "string",
  }),
  ...Object.fromEntries(
    ["string", "Time", "Date", "uint8", "uint16", "uint64", "float32", "float64"].map((n) => [
      n,
      { kind: "SCALAR" },
    ]),
  ),
};

const REF = "kind name ofType { kind name ofType { kind name ofType { kind name } } }";
const names = Object.keys(TYPES).filter((n) => TYPES[n].kind !== "SCALAR");
const QUERY = `query { ${names
  .map(
    (n, i) =>
      `t${i}: __type(name: "${n}") { name kind fields { name args { name type { ${REF} } } type { ${REF} } } inputFields { name type { ${REF} } } }`,
  )
  .join(" ")} }`;

const ref = (t) =>
  t.kind === "NON_NULL" ? `${ref(t.ofType)}!` : t.kind === "LIST" ? `[${ref(t.ofType)}]` : t.name;

// a saved answer may stop at the list of `<field>_in`: its items are what `<field>_neq` takes
const inputRef = (f, all) => {
  const t = all.find((x) => x.name === f.name.replace(/_(not)?in$/, "_neq"));
  return ref(f.type) || (t ? `[${ref(t.type)}!]` : "unknown");
};

async function introspect() {
  const token = process.env.CLOUDFLARE_API_TOKEN;
  if (!token)
    throw new Error(
      "Nothing to read: set CLOUDFLARE_API_TOKEN (Account Analytics: Read), or pass a saved introspection answer.",
    );
  const res = await fetch(URL, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${token}` },
    body: JSON.stringify({ query: QUERY }),
  });
  if (!res.ok) throw new Error(`Cloudflare answered HTTP ${res.status} to the introspection.`);
  return res.json();
}

const [file, on] = process.argv.slice(2);
const answer = file ? JSON.parse(readFileSync(file, "utf8")) : await introspect();
const data = (answer.response ?? answer).data;
if (!data)
  throw new Error("The answer has no data: check the token's Account Analytics permission.");
const live = Object.fromEntries(
  Object.values(data)
    .filter(Boolean)
    .map((t) => [t.name, t]),
);

const types = {};
const missing = [];
for (const [name, hand] of Object.entries(TYPES)) {
  const t = live[name];
  const fields = t?.fields?.length ? t.fields : null;
  const inputs = t?.inputFields?.length ? t.inputFields : null;
  if (fields)
    types[name] = o(
      Object.fromEntries(
        fields.map((f) => [
          f.name,
          {
            type: ref(f.type),
            args: Object.fromEntries((f.args ?? []).map((a) => [a.name, ref(a.type)])),
          },
        ]),
      ),
    );
  else if (inputs)
    types[name] = input(Object.fromEntries(inputs.map((f) => [f.name, inputRef(f, inputs)])));
  else {
    types[name] = hand;
    if (hand.kind !== "SCALAR") missing.push(name);
  }
}

const lines = Object.keys(types)
  .sort()
  .map((n) => `    ${JSON.stringify(n)}: ${JSON.stringify(types[n])}`);
const date = on ?? new Date().toISOString().slice(0, 10);
const out = join(
  dirname(fileURLToPath(import.meta.url)),
  "../server/priv/cloudflare/graphql_schema.json",
);
writeFileSync(
  out,
  `{\n  "source": ${JSON.stringify(URL)},\n  "introspected_on": ${JSON.stringify(date)},\n  "not_introspected": ${JSON.stringify(missing.sort())},\n  "types": {\n${lines.join(",\n")}\n  }\n}\n`,
);
console.log(`${out}: ${lines.length} types, ${missing.length} not introspected`);
