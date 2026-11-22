// Ket custom-provider template: Amazon Bedrock Runtime with IAM credentials (AWS SigV4) (04 §4.1, §4.4; OD-62; #84).
// For a Bedrock API key use the `bedrock-runtime-*` or `bedrock-mantle-*` presets instead (no script). Deploy as a js
// script, attach it to a provider created from the `bedrock-sigv4` preset (api_type custom, settings.supports_stream
// true), and rename SLUG to that provider's slug. base_url: https://bedrock-runtime.<region>.amazonaws.com (the
// region is read from the host).
//
// Credentials: project secrets AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, plus AWS_SESSION_TOKEN for temporary
// (STS) credentials (an empty value means none). The provider's own apiKey is unused.
//
// Client formats (Ket sends the client's own body; nothing is translated):
//   anthropic.messages -> InvokeModel /model/<id>/invoke | /invoke-with-response-stream (anthropic_version
//                         bedrock-2023-05-31); the binary AWS event stream is decoded into Anthropic SSE events
//   openai.chat        -> /openai/v1/chat/completions (SigV4-signed, SSE relayed)
//   openai.responses   -> /openai/v1/responses
// Converse (bedrock-runtime /converse) for models without these APIs comes later (OD-62).
const SLUG = "bedrock";
const SERVICE = "bedrock";

// biome-ignore lint/suspicious/noExplicitAny: provider JSON of any shape
type J = Record<string, any>;
const te = new TextEncoder();

const hex = (b: ArrayBuffer) =>
  [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", te.encode(s)));

async function hmac(key: BufferSource, msg: string): Promise<ArrayBuffer> {
  const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, [
    "sign",
  ]);
  return crypto.subtle.sign("HMAC", k, te.encode(msg));
}

// RFC 3986 unreserved characters stay; everything else is %XX (SigV4 UriEncode)
const uriEncode = (s: string) =>
  encodeURIComponent(s).replace(
    /[!'()*]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
  );

async function secret(name: string): Promise<string> {
  try {
    return (await secrets.get(name)).trim();
  } catch {
    return "";
  }
}

/** The region of an AWS host (`bedrock-runtime.<r>.amazonaws.com`, VPC endpoints, `.amazonaws.com.cn`), else null. */
function regionOf(host: string): string | null {
  if (!/\.amazonaws\.com(\.cn)?$/.test(host)) return null;
  return /(?:^|\.)([a-z]{2}(?:-[a-z]+)+-\d)\./.exec(host)?.[1] ?? null;
}

/** Signs `POST <base><segments>` with SigV4; returns the absolute URL and the headers to send. */
async function sign(baseUrl: string, segments: string[], body: string, now = new Date()) {
  const base = new URL(baseUrl);
  const region = regionOf(base.hostname);
  if (!region) throw new Error("base_url must be https://bedrock-runtime.<region>.amazonaws.com");
  const keyId = await secret("AWS_ACCESS_KEY_ID");
  const key = await secret("AWS_SECRET_ACCESS_KEY");
  if (!keyId || !key)
    throw new Error("project secrets AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are required");
  const token = await secret("AWS_SESSION_TOKEN");

  const path = segments.map(uriEncode).join("/");
  // non-S3 services sign the URI-encoded path encoded once more
  const canonicalPath = segments.map((s) => uriEncode(uriEncode(s))).join("/");
  const amzDate = now
    .toISOString()
    .replace(/[-:]/g, "")
    .replace(/\.\d{3}/, "");
  const day = amzDate.slice(0, 8);
  const payloadHash = await sha256(body);
  const headers: Record<string, string> = {
    host: base.host,
    "x-amz-content-sha256": payloadHash,
    "x-amz-date": amzDate,
    ...(token ? { "x-amz-security-token": token } : {}),
  };
  const names = Object.keys(headers).sort();
  const canonical = [
    "POST",
    `/${canonicalPath}`,
    "",
    ...names.map((n) => `${n}:${headers[n]}`),
    "",
    names.join(";"),
    payloadHash,
  ].join("\n");
  const scope = `${day}/${region}/${SERVICE}/aws4_request`;
  const toSign = ["AWS4-HMAC-SHA256", amzDate, scope, await sha256(canonical)].join("\n");
  let k = await hmac(te.encode(`AWS4${key}`), day);
  for (const part of [region, SERVICE, "aws4_request"]) k = await hmac(k, part);
  const signature = hex(await hmac(k, toSign));
  const { host: _host, ...send } = headers; // Ket sets Host from the URL
  return {
    url: `${base.origin}/${path}`,
    headers: {
      ...send,
      authorization: `AWS4-HMAC-SHA256 Credential=${keyId}/${scope}, SignedHeaders=${names.join(";")}, Signature=${signature}`,
    },
  };
}

function route(format: string, model: string, stream: boolean, body: J) {
  switch (format) {
    case "anthropic.messages": {
      const { model: _m, stream: _s, ...rest } = body;
      return {
        segments: ["model", model, stream ? "invoke-with-response-stream" : "invoke"],
        body: { ...rest, anthropic_version: "bedrock-2023-05-31" },
        accept: stream ? "application/vnd.amazon.eventstream" : "application/json",
      };
    }
    case "openai.chat": {
      const out: J = { ...body, model, stream };
      if (stream) out.stream_options = { ...(body.stream_options ?? {}), include_usage: true };
      return {
        segments: ["openai", "v1", "chat", "completions"],
        body: out,
        accept: accept(stream),
      };
    }
    case "openai.responses":
      return {
        segments: ["openai", "v1", "responses"],
        body: { ...body, model, stream },
        accept: accept(stream),
      };
    default:
      throw new Error(`the bedrock-sigv4 template does not convert ${format} clients`);
  }
}

// the openai.chat final chunk that carries only usage (`choices: []`)
const usageOnly = (format: string, m: J | undefined) =>
  format === "openai.chat" && !!m?.usage && Array.isArray(m.choices) && m.choices.length === 0;

const accept = (stream: boolean) => (stream ? "text/event-stream" : "application/json");

function usageOf(format: string, m: J, u: J): J {
  if (format === "anthropic.messages") {
    const x = m.usage ?? m.message?.usage;
    if (!x) return u;
    return {
      inputTokens: x.input_tokens ?? u.inputTokens ?? 0,
      outputTokens: x.output_tokens ?? u.outputTokens ?? 0,
      cacheReadTokens: x.cache_read_input_tokens ?? u.cacheReadTokens ?? 0,
      cacheWriteTokens: x.cache_creation_input_tokens ?? u.cacheWriteTokens ?? 0,
    };
  }
  const x = m.usage ?? m.response?.usage;
  if (!x) return u;
  const cache =
    x.prompt_tokens_details?.cached_tokens ?? x.input_tokens_details?.cached_tokens ?? 0;
  return {
    inputTokens: (x.prompt_tokens ?? x.input_tokens ?? 0) - cache,
    outputTokens: x.completion_tokens ?? x.output_tokens ?? 0,
    cacheReadTokens: cache,
    reasoningTokens:
      x.completion_tokens_details?.reasoning_tokens ??
      x.output_tokens_details?.reasoning_tokens ??
      0,
  };
}

// --- AWS event stream (application/vnd.amazon.eventstream) ---------------------------------------------------------
// frame: total length (4) | headers length (4) | prelude CRC (4) | headers | payload | message CRC (4)
// shortcut: CRCs are not checked (TLS already guards the bytes); check them if this ever reads untrusted transports.

const b64bytes = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const bytesB64 = (b: Uint8Array) => {
  let s = "";
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s);
};

const HEADER_SIZES: Record<number, number> = { 0: 0, 1: 0, 2: 1, 3: 2, 4: 4, 5: 8, 8: 8, 9: 16 };

function frameHeaders(b: Uint8Array, view: DataView): Record<string, string> {
  const out: Record<string, string> = {};
  let i = 0;
  while (i < b.length) {
    const nameLen = b[i];
    const name = new TextDecoder().decode(b.subarray(i + 1, i + 1 + nameLen));
    const type = b[i + 1 + nameLen];
    i += 2 + nameLen;
    if (type === 6 || type === 7) {
      const len = view.getUint16(i);
      if (type === 7) out[name] = new TextDecoder().decode(b.subarray(i + 2, i + 2 + len));
      i += 2 + len;
    } else if (type in HEADER_SIZES) {
      i += HEADER_SIZES[type];
    } else {
      throw new Error(`event stream header ${name} has unknown type ${type}`);
    }
  }
  return out;
}

/** Splits `bytes` into complete frames; returns them and the incomplete tail. */
function frames(bytes: Uint8Array<ArrayBuffer>): {
  frames: { headers: Record<string, string>; payload: Uint8Array }[];
  rest: Uint8Array<ArrayBuffer>;
} {
  const out = [];
  let off = 0;
  while (bytes.length - off >= 12) {
    const view = new DataView(bytes.buffer, bytes.byteOffset + off);
    const total = view.getUint32(0);
    const hlen = view.getUint32(4);
    if (total < 16 || hlen > total - 16) throw new Error("malformed event stream frame");
    if (bytes.length - off < total) break;
    const h = bytes.subarray(off + 12, off + 12 + hlen);
    const headers = frameHeaders(h, new DataView(h.buffer, h.byteOffset, h.length));
    out.push({ headers, payload: bytes.subarray(off + 12 + hlen, off + total - 4) });
    off += total;
  }
  return { frames: out, rest: bytes.slice(off) };
}

// the verdict code Ket records for an exception frame (anything else: upstream_error)
const ERROR_CODES: Record<string, string> = { throttlingException: "rate_limited" };

const ERROR_TYPES: Record<string, string> = {
  throttlingException: "rate_limit_error",
  serviceUnavailableException: "overloaded_error",
  modelStreamErrorException: "api_error",
  validationException: "invalid_request_error",
};

const p = ai.provider(SLUG);

p.convertRequest = async (ctx) => {
  const r = route(
    ctx.clientFormat,
    ctx.model.upstreamModel,
    ctx.request.stream,
    ctx.request.body as J,
  );
  const body = JSON.stringify(r.body); // a string, so the bytes Ket sends are the bytes signed
  const s = await sign(ctx.provider.baseUrl, r.segments, body);
  return {
    url: s.url,
    headers: { ...s.headers, "content-type": "application/json", accept: r.accept },
    body,
  };
};

p.convertResponse = (ctx) => {
  const body = ctx.upstream.body as J;
  const usage = usageOf(ctx.clientFormat, body, {});
  return { status: ctx.upstream.status, body, ...(Object.keys(usage).length ? { usage } : {}) };
};

p.convertStream = (ctx) => {
  const st = ((ctx.state as J | null) ?? { buf: "", u: {} }) as { buf: string; u: J };
  let u = st.u;
  let buf = st.buf ? b64bytes(st.buf) : new Uint8Array(0);
  let error: { code: string; message: string } | undefined;
  const emit: { event?: string; data?: string }[] = [];
  // include_usage is forced upstream for accounting; the usage-only chunk reaches only clients that asked for it
  const wantUsage = (ctx.request.body as J)?.stream_options?.include_usage === true;
  const relay = (event: string | undefined, data: string) => {
    let m: J | undefined;
    try {
      m = data === "[DONE]" ? undefined : JSON.parse(data);
    } catch {
      // not JSON: relayed as is
    }
    if (m) u = usageOf(ctx.clientFormat, m, u);
    if (!usageOnly(ctx.clientFormat, m) || wantUsage) emit.push(event ? { event, data } : { data });
  };

  for (const e of ctx.events) {
    if (ctx.clientFormat !== "anthropic.messages") {
      if (e.data !== undefined) relay(e.event ?? undefined, e.data); // SSE (the OpenAI routes)
      continue;
    }
    // raw event-stream bytes: base64, or `data` when a chunk happened to be valid UTF-8
    const chunk = e.base64 !== undefined ? b64bytes(e.base64) : te.encode(e.data ?? "");
    const all = new Uint8Array(buf.length + chunk.length);
    all.set(buf);
    all.set(chunk, buf.length);
    const f = frames(all);
    buf = f.rest;
    for (const { headers, payload } of f.frames) {
      const text = new TextDecoder().decode(payload);
      if (headers[":message-type"] === "event" && headers[":event-type"] === "chunk") {
        const ev = new TextDecoder().decode(b64bytes(JSON.parse(text).bytes));
        relay(JSON.parse(ev).type, ev);
      } else if (headers[":message-type"] !== "event") {
        const kind =
          headers[":exception-type"] ?? headers[":error-code"] ?? "internalServerException";
        let message = kind;
        try {
          message = JSON.parse(text).message ?? kind;
        } catch {
          // keep the type name
        }
        const type = ERROR_TYPES[kind] ?? "api_error";
        error = { code: ERROR_CODES[kind] ?? "upstream_error", message };
        emit.push({
          event: "error",
          data: JSON.stringify({ type: "error", error: { type, message } }),
        });
      }
    }
  }
  // shortcut: a partial frame rides in state (≤ 4 KB with usage); a single frame over ~3 KB split across batches fails
  // usage on every batch (Ket keeps the latest), so a client abort still records what was already counted
  return {
    emit,
    state: { buf: bytesB64(buf), u },
    ...(Object.keys(u).length ? { usage: u } : {}),
    ...(error ? { error } : {}),
  };
};

p.convertError = (ctx) => {
  const s = ctx.upstream.status;
  if (s === 429) return { action: "retry", code: "rate_limited", retryAfterMs: 1000 };
  if (s === 401 || s === 403) return { action: "fatal", code: "provider_auth_failed" };
  return { action: s >= 500 ? "fallback" : "fatal", code: "upstream_error" };
};

export {};
