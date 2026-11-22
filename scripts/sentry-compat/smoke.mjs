// CI smoke: real Sentry SDK events must land in ket.crash_occurrences.
//   KET_SENTRY_DSN=http://ket_pk_...@host:port/i/v1/sentry/<project> \
//   KET_CH_URL=http://ket:ket@127.0.0.1:18123 node smoke.mjs                 @sentry/node in-process
//   ... node smoke.mjs --sdk python -- <cmd...>   run <cmd> with SENTRY_DSN set; it prints `event_id=<32 hex>` lines
import { spawn } from "node:child_process";

const { KET_SENTRY_DSN: dsn, KET_CH_URL: chUrl } = process.env;
if (!dsn || !chUrl) {
  console.error("smoke: set KET_SENTRY_DSN and KET_CH_URL");
  process.exit(1);
}

const sep = process.argv.indexOf("--");
const sdkAt = process.argv.indexOf("--sdk");
if (sep > 0 && (sdkAt < 0 || sdkAt + 1 >= sep)) {
  console.error("smoke: --sdk <name> is required before --");
  process.exit(1);
}
const sdk = sep > 0 ? process.argv[sdkAt + 1] : "node";
const ids = sep > 0 ? await runChild(process.argv.slice(sep + 1)) : await sendNode();
// The ids are interpolated into SQL below: only 32 lowercase hex digits pass.
if (ids.length === 0 || !ids.every((id) => /^[0-9a-f]{32}$/.test(id))) {
  console.error(`smoke: ${sdk}: bad or missing event ids: ${JSON.stringify(ids)}`);
  process.exit(1);
}

async function sendNode() {
  const Sentry = await import("@sentry/node");
  Sentry.init({ dsn, release: "smoke@1.0.0", environment: "ci" });
  const id = Sentry.captureException(new Error(`ket sentry smoke ${Date.now()}`));
  if (!(await Sentry.flush(10000))) console.error("smoke: flush timed out (continuing to poll)");
  return [id];
}

async function runChild([cmd, ...args]) {
  const child = spawn(cmd, args, {
    stdio: ["ignore", "pipe", "inherit"],
    env: { ...process.env, SENTRY_DSN: dsn },
  });
  let out = "";
  child.stdout.on("data", (c) => {
    out += c;
    process.stdout.write(c);
  });
  const code = await new Promise((r) => child.on("close", r));
  if (code !== 0) {
    console.error(`smoke: ${sdk}: ${cmd} exited ${code}`);
    process.exit(1);
  }
  return [...out.matchAll(/^event_id=(\S+)\s*$/gm)].map((m) => m[1]);
}

const uuids = ids.map((id) => id.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5"));
const ch = new URL(chUrl);
const auth = `Basic ${Buffer.from(`${decodeURIComponent(ch.username)}:${decodeURIComponent(ch.password)}`).toString("base64")}`;
ch.username = "";
ch.password = "";
const list = uuids.map((u) => `toUUID('${u}')`).join(", ");
const sql = `SELECT uniqExact(uuid) FROM ket.crash_occurrences WHERE uuid IN (${list}) FORMAT TabSeparated`;

let last = "no response";
for (let i = 0; i < 90; i++) {
  try {
    const res = await fetch(ch, { method: "POST", headers: { authorization: auth }, body: sql });
    const text = (await res.text()).trim();
    if (res.ok && Number(text) === uuids.length) {
      console.log(
        `smoke: ${sdk}: ${uuids.length} event(s) stored in ket.crash_occurrences: ${uuids.join(" ")}`,
      );
      process.exit(0);
    }
    last = res.ok ? `found=${text}` : `HTTP ${res.status}: ${text}`;
  } catch (e) {
    last = e.message;
  }
  await new Promise((r) => setTimeout(r, 1000));
}
console.error(
  `smoke: ${sdk}: FAIL ${uuids.length} event(s) not all in ket.crash_occurrences after 90 s (last: ${last})`,
);
process.exit(1);
