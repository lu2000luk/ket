// Ket custom-provider template: Google Vertex AI (04 §4.1, §4.4; #84). Deploy as a js script, attach it to a provider
// created from the `vertex-ai` preset (api_type custom, settings.supports_stream true), and rename SLUG to that
// provider's slug. base_url: https://<region>-aiplatform.googleapis.com/v1/projects/<project>/locations/<region>
// (location global: https://aiplatform.googleapis.com/v1/projects/<project>/locations/global).
//
// Auth: project secret VERTEX_SERVICE_ACCOUNT holds the service-account JSON key; the script signs a self-signed JWT
// (RS256, scope cloud-platform) that Google APIs accept as a Bearer token, so no token exchange runs on the request
// path. A secret value that is not JSON is used as a ready OAuth access token (e.g. from a token refresher).
//
// Client formats (Ket sends the client's own body; nothing is translated):
//   gemini.generate    -> publishers/google/models/<m>:generateContent | :streamGenerateContent?alt=sse (body as is)
//   anthropic.messages -> publishers/anthropic/models/<m>:rawPredict | :streamRawPredict (anthropic_version vertex-2023-10-16)
//   openai.chat        -> endpoints/openapi/chat/completions (model "google/<m>" unless it names a publisher)
// Responses come back in the client's format already, so they pass through; usage is read for accounting.
const SLUG = "vertex";
const SECRET = "VERTEX_SERVICE_ACCOUNT";
const SCOPE = "https://www.googleapis.com/auth/cloud-platform";

// biome-ignore lint/suspicious/noExplicitAny: provider JSON of any shape
type J = Record<string, any>;

// shortcut: per-isolate token cache (isolates are not guaranteed to live long); a fresh JWT costs one RSA sign.
let cached: { key: string; token: string; exp: number } | null = null;

const b64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const b64urlText = (s: string) => b64url(new TextEncoder().encode(s));

function pemBytes(pem: string): Uint8Array<ArrayBuffer> {
  const b = atob(pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""));
  return Uint8Array.from(b, (c) => c.charCodeAt(0));
}

async function accessToken(): Promise<string> {
  const raw = (await secrets.get(SECRET)).trim();
  if (!raw.startsWith("{")) return raw;
  const now = Math.floor(Date.now() / 1000);
  if (cached && cached.key === raw && cached.exp - 300 > now) return cached.token;
  const sa = JSON.parse(raw) as J;
  if (typeof sa.client_email !== "string" || typeof sa.private_key !== "string")
    throw new Error(`${SECRET} is not a service-account key (client_email, private_key)`);
  const head = {
    alg: "RS256",
    typ: "JWT",
    ...(sa.private_key_id ? { kid: sa.private_key_id } : {}),
  };
  const claims = {
    iss: sa.client_email,
    sub: sa.client_email,
    scope: SCOPE,
    iat: now,
    exp: now + 3600,
  };
  const input = `${b64urlText(JSON.stringify(head))}.${b64urlText(JSON.stringify(claims))}`;
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemBytes(sa.private_key),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(input));
  const token = `${input}.${b64url(new Uint8Array(sig))}`;
  cached = { key: raw, token, exp: claims.exp };
  return token;
}

// `@` stays literal: Vertex model versions are `name@version`
const enc = (s: string) => encodeURIComponent(s).replace(/%40/g, "@");

function route(format: string, model: string, stream: boolean, body: J) {
  switch (format) {
    case "gemini.generate":
      return {
        url: `/publishers/google/models/${enc(model)}:${stream ? "streamGenerateContent?alt=sse" : "generateContent"}`,
        body,
      };
    case "anthropic.messages": {
      const { model: _m, ...rest } = body;
      return {
        url: `/publishers/anthropic/models/${enc(model)}:${stream ? "streamRawPredict" : "rawPredict"}`,
        body: { ...rest, anthropic_version: "vertex-2023-10-16", stream },
      };
    }
    case "openai.chat": {
      const out: J = { ...body, model: model.includes("/") ? model : `google/${model}`, stream };
      if (stream) out.stream_options = { ...(body.stream_options ?? {}), include_usage: true };
      return { url: "/endpoints/openapi/chat/completions", body: out };
    }
    default:
      throw new Error(
        `the vertex-ai template does not convert ${format} clients (use openai.chat)`,
      );
  }
}

// usage of one client-format body or stream event, merged into `u`
function usageOf(format: string, m: J, u: J): J {
  if (format === "gemini.generate" && m.usageMetadata) {
    const x = m.usageMetadata;
    const cache = x.cachedContentTokenCount ?? 0;
    return {
      inputTokens: (x.promptTokenCount ?? 0) + (x.toolUsePromptTokenCount ?? 0) - cache,
      outputTokens: (x.candidatesTokenCount ?? 0) + (x.thoughtsTokenCount ?? 0),
      cacheReadTokens: cache,
      reasoningTokens: x.thoughtsTokenCount ?? 0,
    };
  }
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
  if (format === "openai.chat" && m.usage) {
    const x = m.usage;
    const cache = x.prompt_tokens_details?.cached_tokens ?? 0;
    return {
      inputTokens: (x.prompt_tokens ?? 0) - cache,
      outputTokens: x.completion_tokens ?? 0,
      cacheReadTokens: cache,
      reasoningTokens: x.completion_tokens_details?.reasoning_tokens ?? 0,
    };
  }
  return u;
}

const p = ai.provider(SLUG);

p.convertRequest = async (ctx) => {
  const r = route(
    ctx.clientFormat,
    ctx.model.upstreamModel,
    ctx.request.stream,
    ctx.request.body as J,
  );
  return { url: r.url, headers: { authorization: `Bearer ${await accessToken()}` }, body: r.body };
};

p.convertResponse = (ctx) => {
  const body = ctx.upstream.body as J;
  const usage = usageOf(ctx.clientFormat, body, {});
  return { status: ctx.upstream.status, body, ...(Object.keys(usage).length ? { usage } : {}) };
};

// SSE events are already in the client's stream format: relay them, keep the usage so far in state
p.convertStream = (ctx) => {
  let u = ((ctx.state as J | null) ?? {}) as J;
  const emit = [];
  // include_usage is forced upstream for accounting; the usage-only chunk reaches only clients that asked for it
  const wantUsage = (ctx.request.body as J)?.stream_options?.include_usage === true;
  for (const e of ctx.events) {
    if (e.data === undefined) continue;
    let m: J | undefined;
    try {
      m = e.data === "[DONE]" ? undefined : JSON.parse(e.data);
    } catch {
      // not JSON: relayed as is
    }
    if (m) u = usageOf(ctx.clientFormat, m, u);
    const usageOnly =
      ctx.clientFormat === "openai.chat" &&
      !!m?.usage &&
      Array.isArray(m.choices) &&
      m.choices.length === 0;
    if (!usageOnly || wantUsage)
      emit.push(e.event ? { event: e.event, data: e.data } : { data: e.data });
  }
  // usage on every batch (Ket keeps the latest), so a client abort still records what was already counted
  return { emit, state: u, ...(Object.keys(u).length ? { usage: u } : {}) };
};

// a rejected token: a retry would sign the same JWT (same key, same second), so fail; the next request re-signs
p.convertError = (ctx) => {
  const s = ctx.upstream.status;
  if (s === 401 || s === 403) {
    cached = null;
    return { action: "fatal", code: "provider_auth_failed" };
  }
  if (s === 429) return { action: "retry", code: "rate_limited", retryAfterMs: 1000 };
  return { action: s >= 500 ? "fallback" : "fatal", code: "upstream_error" };
};

export {};
