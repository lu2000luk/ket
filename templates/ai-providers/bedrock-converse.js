// AWS Bedrock Converse (bedrock-runtime) as a Ket `custom` provider (04 §4.4, §25.6, OD-62): OpenAI Chat clients
// (and Anthropic Messages clients) to `POST /model/{modelId}/converse` and back, for models that are not on Bedrock
// Mantle (use the Mantle preset with the `openai` or `anthropic` apiType when the model is there).
//
// Set up: a provider { slug: "bedrock", api_type: "custom", base_url: "https://bedrock-runtime.<region>.amazonaws.com",
// api_key: <an Amazon Bedrock API key> }, deploy this script and attach it. Change SLUG if your provider slug differs.
// Auth is the Bedrock API key as a Bearer token: SigV4 needs the secret key inside the script, and keys never enter
// the isolate. Streams are synthesized by Ket from the non-streamed answer (leave supports_stream off): the
// converse-stream endpoint answers AWS event-stream frames, not SSE. **[verify]** against the live API.
const SLUG = "bedrock";

const STOP = {
  end_turn: "stop",
  stop_sequence: "stop",
  max_tokens: "length",
  tool_use: "tool_calls",
  guardrail_intervened: "content_filter",
  content_filtered: "content_filter",
};

const text = (t) => ({ text: t });

// an OpenAI image_url data URL as a Converse image block (remote URLs are not fetched by Bedrock)
function image(url) {
  const m = /^data:image\/(png|jpeg|jpg|gif|webp);base64,(.*)$/s.exec(url ?? "");
  if (!m) return text(`[image: ${url}]`);
  return { image: { format: m[1] === "jpg" ? "jpeg" : m[1], source: { bytes: m[2] } } };
}

function parts(content) {
  if (typeof content === "string") return content === "" ? [] : [text(content)];
  return (content ?? []).flatMap((p) => {
    if (p.type === "text") return [text(p.text)];
    if (p.type === "image_url") return [image(p.image_url?.url)];
    if (p.type === "image" && p.source?.type === "base64")
      return [image(`data:${p.source.media_type};base64,${p.source.data}`)];
    return [];
  });
}

const parse = (s) => {
  try {
    return typeof s === "string" ? JSON.parse(s) : (s ?? {});
  } catch {
    return {};
  }
};

// OpenAI Chat messages → Converse { system, messages }; consecutive same-role turns are merged (Converse needs
// alternating roles) and tool results become user toolResult blocks
function fromOpenAI(body) {
  const system = [];
  const messages = [];
  const push = (role, content) => {
    if (content.length === 0) return;
    const last = messages[messages.length - 1];
    if (last && last.role === role) last.content.push(...content);
    else messages.push({ role, content });
  };
  for (const m of body.messages ?? []) {
    if (m.role === "system" || m.role === "developer") system.push(...parts(m.content));
    else if (m.role === "tool")
      push("user", [
        {
          toolResult: {
            toolUseId: m.tool_call_id,
            content: [text(typeof m.content === "string" ? m.content : JSON.stringify(m.content))],
          },
        },
      ]);
    else if (m.role === "assistant") {
      const calls = (m.tool_calls ?? []).map((c) => ({
        toolUse: { toolUseId: c.id, name: c.function?.name, input: parse(c.function?.arguments) },
      }));
      push("assistant", [...parts(m.content), ...calls]);
    } else push("user", parts(m.content));
  }
  const req = { messages };
  if (system.length) req.system = system;
  const inf = {};
  const max = body.max_completion_tokens ?? body.max_tokens;
  if (max != null) inf.maxTokens = max;
  if (body.temperature != null) inf.temperature = body.temperature;
  if (body.top_p != null) inf.topP = body.top_p;
  if (body.stop != null) inf.stopSequences = Array.isArray(body.stop) ? body.stop : [body.stop];
  if (Object.keys(inf).length) req.inferenceConfig = inf;
  if (body.tools?.length) {
    req.toolConfig = {
      tools: body.tools.map((t) => ({
        toolSpec: {
          name: t.function.name,
          description: t.function.description,
          inputSchema: { json: t.function.parameters ?? { type: "object" } },
        },
      })),
    };
    const tc = body.tool_choice;
    if (tc === "required") req.toolConfig.toolChoice = { any: {} };
    else if (tc?.function?.name) req.toolConfig.toolChoice = { tool: { name: tc.function.name } };
    else if (tc === "auto") req.toolConfig.toolChoice = { auto: {} };
  }
  return req;
}

// Anthropic Messages → Converse (same turn structure, blocks renamed)
function fromAnthropic(body) {
  const block = (b) => {
    if (b.type === "text") return text(b.text);
    if (b.type === "image") return parts([b])[0];
    if (b.type === "tool_use")
      return { toolUse: { toolUseId: b.id, name: b.name, input: b.input } };
    if (b.type === "tool_result")
      return {
        toolResult: {
          toolUseId: b.tool_use_id,
          content: parts(b.content).length ? parts(b.content) : [text("")],
        },
      };
    return null;
  };
  const messages = (body.messages ?? []).map((m) => ({
    role: m.role,
    content: (typeof m.content === "string" ? [{ type: "text", text: m.content }] : m.content)
      .map(block)
      .filter(Boolean),
  }));
  const req = { messages };
  if (body.system) req.system = parts(body.system);
  const inf = {};
  if (body.max_tokens != null) inf.maxTokens = body.max_tokens;
  if (body.temperature != null) inf.temperature = body.temperature;
  if (body.top_p != null) inf.topP = body.top_p;
  if (body.stop_sequences) inf.stopSequences = body.stop_sequences;
  if (Object.keys(inf).length) req.inferenceConfig = inf;
  if (body.tools?.length)
    req.toolConfig = {
      tools: body.tools.map((t) => ({
        toolSpec: {
          name: t.name,
          description: t.description,
          inputSchema: { json: t.input_schema },
        },
      })),
    };
  return req;
}

ai.provider(SLUG).convertRequest = (ctx) => {
  const body = ctx.request.body;
  return {
    url: `/model/${encodeURIComponent(ctx.model.upstreamModel)}/converse`,
    headers: { authorization: "Bearer {{apiKey}}", accept: "application/json" },
    body: ctx.clientFormat === "anthropic.messages" ? fromAnthropic(body) : fromOpenAI(body),
  };
};

ai.provider(SLUG).convertResponse = (ctx) => {
  const up = ctx.upstream.body ?? {};
  const blocks = up.output?.message?.content ?? [];
  const u = up.usage ?? {};
  const usage = {
    inputTokens: u.inputTokens ?? 0,
    outputTokens: u.outputTokens ?? 0,
    cacheReadTokens: u.cacheReadInputTokens,
    cacheWriteTokens: u.cacheWriteInputTokens,
  };
  const model = ctx.model.upstreamModel;
  const content = blocks
    .filter((b) => typeof b.text === "string")
    .map((b) => b.text)
    .join("");
  const tools = blocks.filter((b) => b.toolUse).map((b) => b.toolUse);

  if (ctx.clientFormat === "anthropic.messages") {
    return {
      body: {
        id: "msg_bedrock",
        type: "message",
        role: "assistant",
        model,
        content: blocks
          .map((b) =>
            typeof b.text === "string"
              ? { type: "text", text: b.text }
              : b.toolUse
                ? {
                    type: "tool_use",
                    id: b.toolUse.toolUseId,
                    name: b.toolUse.name,
                    input: b.toolUse.input,
                  }
                : null,
          )
          .filter(Boolean),
        stop_reason:
          up.stopReason === "guardrail_intervened" ? "refusal" : (up.stopReason ?? "end_turn"),
        usage: { input_tokens: usage.inputTokens, output_tokens: usage.outputTokens },
      },
      usage,
    };
  }

  const message = { role: "assistant", content: tools.length && content === "" ? null : content };
  if (tools.length)
    message.tool_calls = tools.map((t) => ({
      id: t.toolUseId,
      type: "function",
      function: { name: t.name, arguments: JSON.stringify(t.input ?? {}) },
    }));
  return {
    body: {
      id: "chatcmpl-bedrock",
      object: "chat.completion",
      created: Math.floor(Date.now() / 1000),
      model,
      choices: [{ index: 0, message, finish_reason: STOP[up.stopReason] ?? "stop" }],
      usage: {
        prompt_tokens: usage.inputTokens,
        completion_tokens: usage.outputTokens,
        total_tokens: usage.inputTokens + usage.outputTokens,
      },
    },
    usage,
  };
};

// Bedrock errors are `{message}` with the status; throttling and 5xx move to the next target
ai.provider(SLUG).convertError = (ctx) => {
  const s = ctx.upstream.status;
  const message = `bedrock ${s}: ${ctx.upstream.body?.message ?? ctx.upstream.body?.Message ?? "error"}`;
  if (s === 401 || s === 403) return { action: "fatal", code: "provider_auth_failed", message };
  if (s === 429) return { action: "fallback", code: "rate_limited", message };
  if (s >= 500) return { action: "fallback", code: "upstream_error", message };
  if (/too long|too many tokens|context/i.test(message))
    return { action: "fatal", code: "context_length_exceeded", message };
  return { action: "fatal", code: "invalid_input", message };
};
