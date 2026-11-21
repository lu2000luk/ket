// CI smoke: a real @sentry/node event must land in ket.crash_occurrences.
//   KET_SENTRY_DSN=http://ket_pk_...@host:port/i/v1/sentry/<project> \
//   KET_CH_URL=http://ket:ket@127.0.0.1:18123 node smoke.mjs
import * as Sentry from "@sentry/node";

const { KET_SENTRY_DSN: dsn, KET_CH_URL: chUrl } = process.env;
if (!dsn || !chUrl) {
  console.error("smoke: set KET_SENTRY_DSN and KET_CH_URL");
  process.exit(1);
}

Sentry.init({ dsn, release: "smoke@1.0.0", environment: "ci" });
const eventId = Sentry.captureException(new Error(`ket sentry smoke ${Date.now()}`));
if (!(await Sentry.flush(10000))) console.error("smoke: flush timed out (continuing to poll)");

const uuid = eventId.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5");
const ch = new URL(chUrl);
const auth = `Basic ${Buffer.from(`${decodeURIComponent(ch.username)}:${decodeURIComponent(ch.password)}`).toString("base64")}`;
ch.username = "";
ch.password = "";
const sql = `SELECT count() FROM ket.crash_occurrences WHERE uuid = toUUID('${uuid}') FORMAT TabSeparated`;

let last = "no response";
for (let i = 0; i < 90; i++) {
  try {
    const res = await fetch(ch, { method: "POST", headers: { authorization: auth }, body: sql });
    const text = (await res.text()).trim();
    if (res.ok && Number(text) >= 1) {
      console.log(`smoke: event ${uuid} stored in ket.crash_occurrences`);
      process.exit(0);
    }
    last = res.ok ? `count=${text}` : `HTTP ${res.status}: ${text}`;
  } catch (e) {
    last = e.message;
  }
  await new Promise((r) => setTimeout(r, 1000));
}
console.error(`smoke: FAIL event ${uuid} not in ket.crash_occurrences after 90 s (last: ${last})`);
process.exit(1);
