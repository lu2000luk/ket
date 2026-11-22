// Live smoke of the AI proxy (04 §21): hand-run before a release with the developer's own provider keys, never in CI
// (OD-72, $0 CI spend). Talks only to a running Ket; Ket talks to the real providers configured there.
//
//   KET_URL=http://127.0.0.1:8080 KET_KEY=ket_sk_... \
//   SMOKE_MODELS="openai=oai/gpt-5.5-mini,anthropic=ant/claude-haiku-5,google=gem/gemini-3-flash,openrouter=or/x/y" \
//   just ai-smoke
//
// Per apiType (one cheap model each, with direct access on): non-streamed, streamed, a tool call, and two identical
// requests with a long shared prefix (the second must report cached tokens). Realtime (04 §25.7):
// SMOKE_REALTIME="openai=oai/gpt-realtime-mini,google=gem/gemini-live-2.5-flash" runs one text turn per protocol over
// /ai/v1/realtime (OpenAI) and the Gemini Live path; transcripts go to live/<apiType>/realtime.jsonl and frame types
// missing from bench/fixtures/ai/realtime/<format>.jsonl are reported. Transcripts go to
// bench/fixtures/ai/live/<apiType>/; event types and fields that the golden streams in bench/fixtures/ai/stream do
// not have are reported, so a fixture can be refreshed.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const fixtures = join(here, "../fixtures/ai");
const BASE = `${process.env.KET_URL || "http://127.0.0.1:8080"}/ai`;
const KEY = process.env.KET_KEY;
const REALTIME = Object.fromEntries(
  (process.env.SMOKE_REALTIME || "")
    .split(",")
    .filter(Boolean)
    .map((kv) => kv.split("=", 2)),
);
const MODELS = Object.fromEntries(
  (process.env.SMOKE_MODELS || "")
    .split(",")
    .filter(Boolean)
    .map((kv) => kv.split("=", 2)),
);
if (!KEY || Object.keys(MODELS).length + Object.keys(REALTIME).length === 0) {
  console.error("set KET_KEY and SMOKE_MODELS (apiType=slug/model,...)");
  process.exit(2);
}

const prefix = `You are a terse assistant. ${"Background facts: the sky is blue. ".repeat(400)}`;
const weather = {
  name: "get_weather",
  description: "Weather for a city",
  schema: { type: "object", properties: { city: { type: "string" } }, required: ["city"] },
};

const shapes = {
  oa_chat: (model, { stream, tools, system }) => ({
    path: "/v1/chat/completions",
    body: {
      model,
      stream,
      max_tokens: 64,
      messages: [
        ...(system ? [{ role: "system", content: system }] : []),
        { role: "user", content: tools ? "Weather in Paris?" : "Say hi." },
      ],
      ...(tools
        ? {
            tools: [
              {
                type: "function",
                function: {
                  name: weather.name,
                  description: weather.description,
                  parameters: weather.schema,
                },
              },
            ],
          }
        : {}),
    },
  }),
  an_msg: (model, { stream, tools, system }) => ({
    path: "/v1/messages",
    body: {
      model,
      stream,
      max_tokens: 64,
      ...(system
        ? { system: [{ type: "text", text: system, cache_control: { type: "ephemeral" } }] }
        : {}),
      messages: [{ role: "user", content: tools ? "Weather in Paris?" : "Say hi." }],
      ...(tools
        ? {
            tools: [
              {
                name: weather.name,
                description: weather.description,
                input_schema: weather.schema,
              },
            ],
          }
        : {}),
    },
  }),
  gm_gen: (model, { stream, tools, system }) => ({
    path: `/v1beta/models/${model}:${stream ? "streamGenerateContent?alt=sse" : "generateContent"}`,
    body: {
      ...(system ? { systemInstruction: { parts: [{ text: system }] } } : {}),
      contents: [{ role: "user", parts: [{ text: tools ? "Weather in Paris?" : "Say hi." }] }],
      ...(tools
        ? {
            tools: [
              {
                functionDeclarations: [
                  {
                    name: weather.name,
                    description: weather.description,
                    parametersJsonSchema: weather.schema,
                  },
                ],
              },
            ],
          }
        : {}),
    },
  }),
};
const formatOf = {
  openai: "oa_chat",
  openrouter: "oa_chat",
  anthropic: "an_msg",
  google: "gm_gen",
};

async function call(format, model, opts) {
  const { path, body } = shapes[format](model, opts);
  const t0 = performance.now();
  const res = await fetch(BASE + path, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${KEY}`,
      "x-api-key": KEY,
      "x-goog-api-key": KEY,
      "anthropic-version": "2023-06-01",
    },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  return {
    status: res.status,
    ms: Math.round(performance.now() - t0),
    timing: res.headers.get("server-timing"),
    text,
  };
}

// "<event or type>:<sorted top-level keys>" per SSE event
function shapes_of(sse) {
  const out = new Set();
  for (const block of sse.split(/\r?\n\r?\n/)) {
    const event = /^event: ?(.*)$/m.exec(block)?.[1];
    const data = /^data: ?(.*)$/m.exec(block)?.[1];
    if (!data || data === "[DONE]") continue;
    try {
      const obj = JSON.parse(data);
      out.add(`${event || obj.type || "data"}:${Object.keys(obj).sort().join(",")}`);
    } catch {
      out.add(`${event || "data"}:<not json>`);
    }
  }
  return out;
}

function cached(format, text) {
  const j = JSON.parse(text);
  if (format === "oa_chat") return j.usage?.prompt_tokens_details?.cached_tokens || 0;
  if (format === "an_msg") return j.usage?.cache_read_input_tokens || 0;
  return j.usageMetadata?.cachedContentTokenCount || 0;
}

let failed = 0;
for (const [apiType, model] of Object.entries(MODELS)) {
  const format = formatOf[apiType];
  if (!format) {
    console.error(`unknown apiType ${apiType}`);
    failed++;
    continue;
  }
  const dir = join(fixtures, "live", apiType);
  mkdirSync(dir, { recursive: true });
  const cases = {
    plain: await call(format, model, { stream: false }),
    stream: await call(format, model, { stream: true }),
    tools: await call(format, model, { stream: false, tools: true }),
    cache_1: await call(format, model, { stream: false, system: prefix }),
    cache_2: await call(format, model, { stream: false, system: prefix }),
  };
  for (const [name, r] of Object.entries(cases)) {
    writeFileSync(join(dir, `${name}.${name === "stream" ? "sse" : "json"}`), r.text);
    const ok = r.status >= 200 && r.status < 300;
    if (!ok) failed++;
    console.log(`${apiType} ${name}: ${r.status} ${r.ms} ms (${r.timing || "no server-timing"})`);
  }
  if (cases.cache_2.status === 200 && cached(format, cases.cache_2.text) === 0) {
    console.log(`${apiType}: second identical request reported no cached tokens`);
    failed++;
  }
  const golden = shapes_of(readFileSync(join(fixtures, "stream", `${format}.sse`), "utf8"));
  const fresh = [...shapes_of(cases.stream.text)].filter((s) => !golden.has(s));
  if (fresh.length)
    console.log(`${apiType}: stream shapes not in the golden fixture:\n  ${fresh.join("\n  ")}`);
}
// one text turn over a realtime WebSocket; resolves with the frames seen
function realtime(apiType, model) {
  const ws_base = BASE.replace(/^http/, "ws");
  const gemini = apiType === "google";
  const url = gemini
    ? `${ws_base}/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=${KEY}`
    : `${ws_base}/v1/realtime?model=${encodeURIComponent(model)}`;
  const ws = gemini
    ? new WebSocket(url)
    : new WebSocket(url, ["realtime", `openai-insecure-api-key.${KEY}`]);
  const frames = [];
  const send = (f) => {
    frames.push({ from: "client", frame: f });
    ws.send(JSON.stringify(f));
  };
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      ws.close();
      resolve({ ok: false, frames, why: "timeout" });
    }, 30_000);
    const done = (ok, why) => {
      clearTimeout(timer);
      ws.close();
      resolve({ ok, frames, why });
    };
    ws.onopen = () => {
      if (gemini)
        send({
          setup: { model: `models/${model}`, generationConfig: { responseModalities: ["TEXT"] } },
        });
    };
    ws.onerror = () => done(false, "socket error");
    ws.onclose = (e) => done(false, `closed ${e.code} ${e.reason}`);
    ws.onmessage = async (e) => {
      const text = typeof e.data === "string" ? e.data : await e.data.text();
      const f = JSON.parse(text);
      frames.push({ from: "server", frame: f });
      if (gemini) {
        if (f.setupComplete)
          send({
            clientContent: {
              turns: [{ role: "user", parts: [{ text: "Say hi." }] }],
              turnComplete: true,
            },
          });
        if (f.serverContent?.turnComplete) done(true);
      } else {
        if (f.type === "session.created") {
          send({
            type: "session.update",
            session: { type: "realtime", output_modalities: ["text"] },
          });
          send({
            type: "conversation.item.create",
            item: {
              type: "message",
              role: "user",
              content: [{ type: "input_text", text: "Say hi." }],
            },
          });
          send({ type: "response.create" });
        }
        if (f.type === "response.done") done(true);
        if (f.type === "error") done(false, f.error?.message);
      }
    };
  });
}

const frameKey = ({ from, frame }) =>
  `${from}:${frame.type || Object.keys(frame).sort().join(",")}`;

for (const [apiType, model] of Object.entries(REALTIME)) {
  const format = apiType === "google" ? "gm_live" : "oa_realtime";
  const dir = join(fixtures, "live", apiType);
  mkdirSync(dir, { recursive: true });
  const t0 = performance.now();
  const r = await realtime(apiType, model);
  writeFileSync(join(dir, "realtime.jsonl"), r.frames.map((f) => JSON.stringify(f)).join("\n"));
  console.log(
    `${apiType} realtime: ${r.ok ? "ok" : `failed (${r.why})`} ${Math.round(performance.now() - t0)} ms`,
  );
  if (!r.ok) failed++;
  const golden = new Set(
    readFileSync(join(fixtures, "realtime", `${format}.jsonl`), "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => frameKey(JSON.parse(l))),
  );
  const fresh = [...new Set(r.frames.map(frameKey))].filter((k) => !golden.has(k));
  if (fresh.length)
    console.log(`${apiType}: realtime frames not in the golden fixture:\n  ${fresh.join("\n  ")}`);
}
process.exit(failed ? 1 : 0);
