// Records real Sentry SDK requests as Ket ingest fixtures (server/test/fixtures/sentry).
//   node record.mjs                          JS scenarios (@sentry/node, @sentry/browser under Node)
//   node record.mjs --family <f> -- <cmd...> run <cmd> with SENTRY_DSN set; name captures <f>-<kind>
import { spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { userInfo } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { brotliDecompressSync, gunzipSync, gzipSync, inflateSync } from "node:zlib";

const OUT = join(dirname(fileURLToPath(import.meta.url)), "../../server/test/fixtures/sentry");
const KEY = `ket_pk_${"A".repeat(36)}`;
mkdirSync(OUT, { recursive: true });

let label = null; // fixture name for the next event envelope (in-process scenarios)
let family = "node";
const notes = {};
const used = new Set();
const recorded = [];

function decode(body, encoding) {
  if (encoding === "gzip") return gunzipSync(body);
  if (encoding === "deflate") return inflateSync(body);
  if (encoding === "br") return brotliDecompressSync(body);
  return body;
}

// Stack frames hold absolute paths: the local user name (and its 8.3 short form) becomes x's of the same length,
// so every item `length` stays right; a gzip body is re-gzipped (the bytes are then no longer the SDK's own).
function sanitize(body, encoding) {
  const user = userInfo().username;
  const names = [user, user.toUpperCase(), `${user.slice(0, 6).toUpperCase()}~1`];
  let text = decode(body, encoding).toString("latin1");
  const before = text;
  for (const n of names) text = text.split(n).join("x".repeat(n.length));
  if (text === before) return body;
  const out = Buffer.from(text, "latin1");
  return encoding === "gzip" ? gzipSync(out) : out;
}

// Item headers only; payloads are skipped by `length` when present, else up to the next newline.
function itemHeaders(buf) {
  const lines = [];
  let pos = 0;
  const next = () => {
    const nl = buf.indexOf(10, pos);
    const line = buf.subarray(pos, nl < 0 ? buf.length : nl).toString();
    pos = nl < 0 ? buf.length : nl + 1;
    return line;
  };
  const header = JSON.parse(next());
  while (pos < buf.length) {
    const line = next();
    if (!line) continue;
    const item = JSON.parse(line);
    let payload;
    if (typeof item.length === "number") {
      payload = buf.subarray(pos, pos + item.length);
      pos += item.length + 1;
    } else payload = Buffer.from(next());
    lines.push({ item, payload });
  }
  return { header, items: lines };
}

function nameFor(items) {
  const types = items.map((i) => i.item.type);
  if (types.includes("event") && label) return label;
  if (types.includes("event")) {
    const ev = JSON.parse(items.find((i) => i.item.type === "event").payload);
    return `${family}-${ev.exception ? "exception" : "message"}`;
  }
  return `${family}-${types[0]}`;
}

function unique(name) {
  let n = name;
  for (let i = 2; used.has(n); i++) n = `${name}-${i}`;
  used.add(n);
  return n;
}

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const body = Buffer.concat(chunks);
    const url = new URL(req.url, "http://x");
    let id = "";
    try {
      const { header, items } = itemHeaders(decode(body, req.headers["content-encoding"]));
      id = header.event_id ?? "";
      const base = nameFor(items);
      // Keep only the first envelope of each SDK-initiated kind (sessions repeat on every flush).
      if (used.has(base) && !items.some((i) => i.item.type === "event")) return reply(res, id);
      const name = unique(base);
      const event = items.find((i) => i.item.type === "event");
      const sdk = header.sdk ?? (event && JSON.parse(event.payload).sdk) ?? {};
      const meta = {
        sdk: sdk.name ?? null,
        sdk_version: sdk.version ?? null,
        method: req.method,
        path: url.pathname,
        query: Object.fromEntries(url.searchParams),
        headers: Object.fromEntries(
          ["content-type", "content-encoding", "x-sentry-auth", "user-agent"]
            .filter((h) => req.headers[h] !== undefined)
            .map((h) => [h, req.headers[h]]),
        ),
        note: notes[name] ?? `Recorded by scripts/sentry-compat/record.mjs (family ${family}).`,
      };
      writeFileSync(join(OUT, `${name}.body`), sanitize(body, req.headers["content-encoding"]));
      writeFileSync(join(OUT, `${name}.json`), `${JSON.stringify(meta, null, 2)}\n`);
      recorded.push(`${name}: ${items.map((i) => i.item.type).join(",")}`);
    } catch (e) {
      console.error(`unparseable request ${req.method} ${req.url}: ${e.message}`);
      process.exitCode = 1;
    }
    reply(res, id);
  });
});

function reply(res, id) {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id }));
}
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const dsn = `http://${KEY}@127.0.0.1:${server.address().port}/i/v1/sentry/7`;

const sep = process.argv.indexOf("--");
if (sep > 0) {
  family = process.argv[process.argv.indexOf("--family") + 1];
  const [cmd, ...args] = process.argv.slice(sep + 1);
  // Async spawn: the listener in this process must keep serving while the child runs.
  const code = await new Promise((r) =>
    spawn(cmd, args, { stdio: "inherit", env: { ...process.env, SENTRY_DSN: dsn } }).on("exit", r),
  );
  if (code !== 0) {
    console.error(`${cmd} exited ${code}`);
    process.exitCode = 1;
  }
} else {
  await recordJs();
}
console.log(recorded.join("\n"));
server.close();
process.exit();

function chained() {
  const cause = new TypeError("database connection refused");
  return new Error("failed to load dashboard", { cause });
}

async function recordJs() {
  const Sentry = await import("@sentry/node");
  const B = await import("@sentry/browser");

  // serverName: keep the recording machine's hostname out of the fixtures.
  Sentry.init({ dsn, release: "app@1.2.3", environment: "staging", serverName: "recorder" });
  Sentry.setUser({ id: "u_123", email: "a@example.com", ip_address: "10.0.0.1" });
  Sentry.setTags({ region: "eu-west", feature: "checkout" });
  Sentry.setExtra("cart_size", 3);
  Sentry.addBreadcrumb({ category: "auth", message: "user signed in", level: "info" });
  Sentry.addBreadcrumb({
    type: "http",
    category: "http",
    data: { method: "GET", url: "/api/cart", status_code: 200 },
  });
  Sentry.addBreadcrumb({ category: "ui.click", message: "button#pay" });

  label = "node-exception";
  notes[label] =
    "@sentry/node, default integrations, user/tags/extra/3 breadcrumbs, Error with cause (linked errors), attachment state.json.";
  Sentry.withScope((scope) => {
    scope.addAttachment({ filename: "state.json", data: '{"a":1}' });
    Sentry.captureException(chained());
  });
  await Sentry.flush(5000);

  label = "node-message";
  notes[label] = '@sentry/node captureMessage("hello", "warning").';
  Sentry.captureMessage("hello", "warning");
  await Sentry.flush(5000);

  label = "node-large";
  notes[label] =
    "@sentry/node exception with ~40 KiB extra; the node transport gzips bodies over 32 KiB.";
  Sentry.withScope((scope) => {
    scope.setExtra("blob", "x".repeat(40 * 1024));
    Sentry.captureException(new Error("large payload"));
  });
  await Sentry.flush(5000);
  label = null;
  await Sentry.close(5000); // flushes any session / client_report envelopes as node-<type>

  family = "browser";
  label = "browser-exception";
  notes[label] =
    "@sentry/browser BrowserClient + makeFetchTransport run under Node (not a real browser), only linkedErrorsIntegration, Error with cause.";
  const client = new B.BrowserClient({
    dsn,
    transport: B.makeFetchTransport,
    stackParser: B.defaultStackParser,
    integrations: [B.linkedErrorsIntegration()],
    release: "app@1.2.3",
    environment: "staging",
  });
  const scope = new B.Scope();
  scope.setClient(client);
  client.init();
  scope.setUser({ id: "u_123" });
  scope.captureException(chained());
  await client.flush(5000);
  label = null;
  await client.close(5000);
}
