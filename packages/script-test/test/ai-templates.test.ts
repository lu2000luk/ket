// The shipped custom-provider templates (templates/ai-providers, 04 §4.4, #84) in real workerd: every
// simulate_convert fixture (<template>.fixtures.json) through convertRequest / convertResponse / convertError /
// convertStream, plus the parts fixtures cannot pin: the Vertex self-signed JWT (verified with the public key), the
// SigV4 signature (recomputed here with node:crypto) and the binary AWS event stream split across batches.
import { createHash, createHmac, generateKeyPairSync, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { after, beforeEach, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { crc32 } from "node:zlib";
import { configure, expect, invoke, reset, stop } from "../src/index.ts";

// biome-ignore lint/suspicious/noExplicitAny: provider JSON of any shape
type J = Record<string, any>;

const dir = (f: string) =>
  fileURLToPath(new URL(`../../../templates/ai-providers/${f}`, import.meta.url));
const load = (id: string) => JSON.parse(readFileSync(dir(`${id}.fixtures.json`), "utf8"));

configure({ root: fileURLToPath(new URL("./", import.meta.url)) });
beforeEach(() => reset());
after(() => stop());

// what Ket.AI.Adapter.Custom.ctx/4 builds
function ctx(slug: string, baseUrl: string, input: J, extra: J = {}): J {
  return {
    env: { id: "env_test" },
    provider: { id: "prv_test", slug, baseUrl, settings: { supports_stream: true } },
    operation: "chat",
    clientFormat: input.client_format ?? "openai.chat",
    model: { kind: "chat", upstreamModel: input.model },
    request: { body: input.body, stream: input.stream ?? false, headers: input.headers ?? {} },
    ...extra,
  };
}

async function call(
  slug: string,
  hook: string,
  c: J,
  script: string,
  secrets: Record<string, string>,
) {
  return invoke(`ai.provider.${hook}:${slug}`, c, { script, secrets });
}

const TEMPLATES = [
  { id: "vertex-ai", slug: "vertex" },
  { id: "bedrock-sigv4", slug: "bedrock" },
];

for (const { id, slug } of TEMPLATES) {
  const fx = load(id);
  const script = dir(`${id}.ts`);

  describe(`${id}: simulate_convert fixtures`, () => {
    for (const k of fx.cases) {
      test(k.name, async () => {
        const base = ctx(slug, fx.base_url, k.input);
        const req = await call(slug, "convertRequest", base, script, fx.secrets);

        if (k.expect.request_error) {
          expect(req.status).toBe("error");
          expect(req.error?.message ?? "").toContain(k.expect.request_error);
          return;
        }

        expect(req.status).toBe("ok");
        const r = req.result as J;
        if (k.expect.request) expect(r).toMatchObject(k.expect.request);
        const body = typeof r.body === "string" ? JSON.parse(r.body) : r.body;
        if (k.expect.request_json) expect(body).toMatchObject(k.expect.request_json);
        for (const f of k.expect.request_body_lacks ?? []) expect(f in body).toBe(false);

        if (k.input.upstream) {
          const up = { status: 200, headers: {}, ...k.input.upstream };
          const hook = up.status >= 400 ? "convertError" : "convertResponse";
          const res = await call(slug, hook, { ...base, upstream: up }, script, fx.secrets);
          expect(res.status).toBe("ok");
          expect(res.result).toMatchObject(up.status >= 400 ? k.expect.verdict : k.expect.response);
        }

        if (k.input.upstream_events) {
          const c = {
            ...base,
            events: k.input.upstream_events,
            state: k.input.state ?? null,
            final: k.input.final ?? true,
          };
          const res = await call(slug, "convertStream", c, script, fx.secrets);
          expect(res.status).toBe("ok");
          expect(res.result).toMatchObject(k.expect.stream);
        }
      });
    }
  });
}

describe("vertex-ai: service-account auth", () => {
  const script = dir("vertex-ai.ts");
  const fx = load("vertex-ai");

  test("a service-account key becomes an RS256 JWT with the cloud-platform scope, signed by that key", async () => {
    const { privateKey, publicKey } = generateKeyPairSync("rsa", {
      modulusLength: 2048,
      privateKeyEncoding: { type: "pkcs8", format: "pem" },
      publicKeyEncoding: { type: "spki", format: "pem" },
    });
    const sa = {
      type: "service_account",
      client_email: "ket@acme.iam.gserviceaccount.com",
      private_key: privateKey,
      private_key_id: "kid1",
    };
    const input = {
      client_format: "gemini.generate",
      model: "gemini-2.5-flash",
      body: { contents: [] },
    };
    const r = await call("vertex", "convertRequest", ctx("vertex", fx.base_url, input), script, {
      VERTEX_SERVICE_ACCOUNT: JSON.stringify(sa),
    });
    expect(r.status).toBe("ok");
    const jwt = String((r.result as J).headers.authorization).replace(/^Bearer /, "");
    const [h, c, s] = jwt.split(".");
    const dec = (x: string) => JSON.parse(Buffer.from(x, "base64url").toString("utf8"));
    expect(dec(h)).toEqual({ alg: "RS256", typ: "JWT", kid: "kid1" });
    const claims = dec(c);
    expect(claims).toMatchObject({
      iss: sa.client_email,
      sub: sa.client_email,
      scope: "https://www.googleapis.com/auth/cloud-platform",
    });
    expect(claims.exp - claims.iat).toBe(3600);
    expect(
      verify("RSA-SHA256", Buffer.from(`${h}.${c}`), publicKey, Buffer.from(s, "base64url")),
    ).toBe(true);
  });

  test("a key that is neither a token nor a service account fails closed", async () => {
    const input = { client_format: "gemini.generate", model: "g", body: { contents: [] } };
    const r = await call("vertex", "convertRequest", ctx("vertex", fx.base_url, input), script, {
      VERTEX_SERVICE_ACCOUNT: '{"type":"authorized_user"}',
    });
    expect(r.status).toBe("error");
    expect(r.error?.message ?? "").toContain("not a service-account key");
  });
});

describe("bedrock-sigv4: signing and the event stream", () => {
  const script = dir("bedrock-sigv4.ts");
  const fx = load("bedrock-sigv4");
  const secrets = { ...fx.secrets, AWS_SESSION_TOKEN: "FwoGZXIvYXdzEXAMPLE" };

  const hmac = (k: Buffer | string, m: string) => createHmac("sha256", k).update(m).digest();
  const sha = (s: string) => createHash("sha256").update(s).digest("hex");

  test("the Authorization header is a valid SigV4 signature over the double-encoded path and the exact body", async () => {
    const input = {
      client_format: "anthropic.messages",
      model: "anthropic.claude-sonnet-5-v1:0",
      body: { max_tokens: 8, messages: [] },
    };
    const r = await call(
      "bedrock",
      "convertRequest",
      ctx("bedrock", fx.base_url, input),
      script,
      secrets,
    );
    expect(r.status).toBe("ok");
    const out = r.result as J;
    const hd = out.headers as Record<string, string>;
    const date = hd["x-amz-date"];
    expect(date).toMatch(/^\d{8}T\d{6}Z$/);
    expect(hd["x-amz-content-sha256"]).toBe(sha(out.body));
    expect(hd["x-amz-security-token"]).toBe(secrets.AWS_SESSION_TOKEN);

    const signed = "host;x-amz-content-sha256;x-amz-date;x-amz-security-token";
    const canonical = [
      "POST",
      "/model/anthropic.claude-sonnet-5-v1%253A0/invoke",
      "",
      "host:bedrock-runtime.us-east-1.amazonaws.com",
      `x-amz-content-sha256:${sha(out.body)}`,
      `x-amz-date:${date}`,
      `x-amz-security-token:${secrets.AWS_SESSION_TOKEN}`,
      "",
      signed,
      sha(out.body),
    ].join("\n");
    const scope = `${date.slice(0, 8)}/us-east-1/bedrock/aws4_request`;
    const toSign = ["AWS4-HMAC-SHA256", date, scope, sha(canonical)].join("\n");
    let k = hmac(`AWS4${secrets.AWS_SECRET_ACCESS_KEY}`, date.slice(0, 8));
    for (const p of ["us-east-1", "bedrock", "aws4_request"]) k = hmac(k, p);
    const sig = createHmac("sha256", k).update(toSign).digest("hex");
    expect(hd.authorization).toBe(
      `AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/${scope}, SignedHeaders=${signed}, Signature=${sig}`,
    );
  });

  test("missing IAM secrets fail closed", async () => {
    const input = { client_format: "anthropic.messages", model: "m", body: { messages: [] } };
    const r = await call(
      "bedrock",
      "convertRequest",
      ctx("bedrock", fx.base_url, input),
      script,
      {},
    );
    expect(r.status).toBe("error");
    expect(r.error?.message ?? "").toContain("AWS_ACCESS_KEY_ID");
  });

  // an AWS event-stream frame with string headers
  function frame(headers: Record<string, string>, payload: string): Buffer {
    const h = Buffer.concat(
      Object.entries(headers).map(([k, v]) => {
        const len = Buffer.alloc(2);
        len.writeUInt16BE(Buffer.byteLength(v));
        return Buffer.concat([
          Buffer.from([Buffer.byteLength(k)]),
          Buffer.from(k),
          Buffer.from([7]),
          len,
          Buffer.from(v),
        ]);
      }),
    );
    const p = Buffer.from(payload);
    const prelude = Buffer.alloc(8);
    prelude.writeUInt32BE(12 + h.length + p.length + 4, 0);
    prelude.writeUInt32BE(h.length, 4);
    const pc = Buffer.alloc(4);
    pc.writeUInt32BE(crc32(prelude));
    const msg = Buffer.concat([prelude, pc, h, p]);
    const mc = Buffer.alloc(4);
    mc.writeUInt32BE(crc32(msg));
    return Buffer.concat([msg, mc]);
  }

  const chunk = (ev: J) =>
    frame(
      { ":event-type": "chunk", ":content-type": "application/json", ":message-type": "event" },
      JSON.stringify({ bytes: Buffer.from(JSON.stringify(ev)).toString("base64") }),
    );

  const EVENTS = [
    {
      type: "message_start",
      message: {
        id: "msg_1",
        type: "message",
        role: "assistant",
        content: [],
        usage: { input_tokens: 12, output_tokens: 1 },
      },
    },
    { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } },
    { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "Hi" } },
    { type: "content_block_stop", index: 0 },
    { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 3 } },
    { type: "message_stop" },
  ];

  const streamCtx = (events: J[], state: unknown, final: boolean) =>
    ctx(
      "bedrock",
      fx.base_url,
      { client_format: "anthropic.messages", model: "m", stream: true, body: {} },
      { events, state, final },
    );

  test("binary frames split mid-frame across batches become Anthropic SSE events with exact usage", async () => {
    const all = Buffer.concat(EVENTS.map(chunk));
    const cut = chunk(EVENTS[0]).length + chunk(EVENTS[1]).length + 7; // inside the third frame
    const b1 = [
      { base64: all.subarray(0, 20).toString("base64") },
      { base64: all.subarray(20, cut).toString("base64") },
    ];
    const r1 = await call(
      "bedrock",
      "convertStream",
      streamCtx(b1, null, false),
      script,
      fx.secrets,
    );
    expect(r1.status).toBe("ok");
    const o1 = r1.result as J;
    expect(o1.emit.map((e: J) => e.event)).toEqual(["message_start", "content_block_start"]);
    expect(JSON.parse(o1.emit[0].data)).toEqual(EVENTS[0]);
    // usage on every batch, so an abort before the final call still has message_start's counts
    expect(o1.usage).toMatchObject({ inputTokens: 12, outputTokens: 1 });
    expect(o1.state.buf.length).toBeGreaterThan(0);

    const r2 = await call(
      "bedrock",
      "convertStream",
      streamCtx([{ base64: all.subarray(cut).toString("base64") }], o1.state, true),
      script,
      fx.secrets,
    );
    expect(r2.status).toBe("ok");
    const o2 = r2.result as J;
    expect(o2.emit.map((e: J) => e.event)).toEqual([
      "content_block_delta",
      "content_block_stop",
      "message_delta",
      "message_stop",
    ]);
    expect(JSON.parse(o2.emit[0].data)).toEqual(EVENTS[2]);
    expect(o2.usage).toMatchObject({ inputTokens: 12, outputTokens: 3 });
    expect(o2.state.buf).toBe("");
  });

  test("an exception frame becomes the Anthropic error event", async () => {
    const exc = frame(
      {
        ":exception-type": "throttlingException",
        ":content-type": "application/json",
        ":message-type": "exception",
      },
      JSON.stringify({ message: "Too many requests" }),
    );
    const r = await call(
      "bedrock",
      "convertStream",
      streamCtx([{ base64: exc.toString("base64") }], null, true),
      script,
      fx.secrets,
    );
    expect(r.status).toBe("ok");
    const e = (r.result as J).emit[0];
    expect(e.event).toBe("error");
    expect(JSON.parse(e.data)).toEqual({
      type: "error",
      error: { type: "rate_limit_error", message: "Too many requests" },
    });
    // reported to Ket too, so the request is recorded as failed and its usage estimated
    expect((r.result as J).error).toEqual({ code: "rate_limited", message: "Too many requests" });
  });

  const scopeOf = (r: J) =>
    /Credential=[^/]+\/\d{8}\/([^/]+)\//.exec((r.result as J).headers.authorization)?.[1];

  test("the region comes from VPC endpoint and .cn hosts; a non-AWS host fails closed", async () => {
    const input = { client_format: "anthropic.messages", model: "m", body: { messages: [] } };
    for (const [base, region] of [
      ["https://vpce-0abc-1xyz.bedrock-runtime.eu-west-3.vpce.amazonaws.com", "eu-west-3"],
      ["https://bedrock-runtime.cn-north-1.amazonaws.com.cn", "cn-north-1"],
      ["https://bedrock-runtime.us-gov-west-1.amazonaws.com", "us-gov-west-1"],
    ]) {
      const r = await call(
        "bedrock",
        "convertRequest",
        ctx("bedrock", base, input),
        script,
        secrets,
      );
      expect(r.status).toBe("ok");
      expect(scopeOf(r)).toBe(region);
    }
    const bad = "https://bedrock-runtime.us-east-1.amazonaws.com.evil.io";
    const r = await call("bedrock", "convertRequest", ctx("bedrock", bad, input), script, secrets);
    expect(r.status).toBe("error");
    expect(r.error?.message ?? "").toContain("base_url must be");
  });

  test("a client anthropic_version does not override Bedrock's", async () => {
    const input = {
      client_format: "anthropic.messages",
      model: "m",
      body: { anthropic_version: "2023-06-01", messages: [] },
    };
    const r = await call(
      "bedrock",
      "convertRequest",
      ctx("bedrock", fx.base_url, input),
      script,
      secrets,
    );
    expect(JSON.parse((r.result as J).body).anthropic_version).toBe("bedrock-2023-05-31");
  });

  test("the usage-only openai.chat chunk reaches a client that asked for include_usage", async () => {
    const usage = '{"choices":[],"usage":{"prompt_tokens":9,"completion_tokens":2}}';
    const r = await call(
      "bedrock",
      "convertStream",
      ctx(
        "bedrock",
        fx.base_url,
        { model: "m", stream: true, body: { stream_options: { include_usage: true } } },
        { events: [{ data: usage }, { data: "[DONE]" }], state: null, final: true },
      ),
      script,
      secrets,
    );
    expect((r.result as J).emit).toEqual([{ data: usage }, { data: "[DONE]" }]);
    expect((r.result as J).usage).toMatchObject({ inputTokens: 9, outputTokens: 2 });
  });
});
