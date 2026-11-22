// Conversion script of the bench `custom` provider (04 §4.4, §19 AI23 to AI25, spike S-AI-3): OpenAI Chat clients
// to bench/mock-provider's bespoke `/custom/generate` wire format and back. Deploy it as a js script, attach it to a
// provider { slug: "mockc", api_type: "custom", base_url: "http://<mock>:19400", settings: { supports_stream: true } }
// and turn direct access on for `mockc/m` (plus the knob variants the scenarios use). Server tests run the Elixir
// twin of this script (server/test/ket_web/ai_custom_test.exs, Converter).
const SLUG = "mockc";

const prompt = (body) =>
  (body.messages ?? []).map((m) => (typeof m.content === "string" ? m.content : "")).join("\n");

const chunk = (m) => ({ data: JSON.stringify(m) });

ai.provider(SLUG).convertRequest = (ctx) => ({
  url: "/custom/generate",
  headers: { authorization: "Bearer {{apiKey}}" },
  body: {
    model: ctx.model.upstreamModel,
    input: prompt(ctx.request.body),
    stream: ctx.request.stream,
  },
});

ai.provider(SLUG).convertResponse = (ctx) => {
  const up = ctx.upstream.body;
  return {
    body: {
      id: "chatcmpl-c",
      object: "chat.completion",
      model: ctx.model.upstreamModel,
      choices: [
        { index: 0, message: { role: "assistant", content: up.text }, finish_reason: "stop" },
      ],
      usage: { prompt_tokens: up.tokens.in, completion_tokens: up.tokens.out },
    },
    usage: { inputTokens: up.tokens.in, outputTokens: up.tokens.out },
  };
};

ai.provider(SLUG).convertStream = (ctx) => {
  const emit = [];
  let usage;
  for (const e of ctx.events) {
    if (e.event === "token") {
      const t = JSON.parse(e.data).t;
      emit.push(
        chunk({ object: "chat.completion.chunk", choices: [{ index: 0, delta: { content: t } }] }),
      );
    } else if (e.event === "done") {
      const tokens = JSON.parse(e.data).tokens;
      usage = { inputTokens: tokens.in, outputTokens: tokens.out };
      emit.push(chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }));
      emit.push(
        chunk({ choices: [], usage: { prompt_tokens: tokens.in, completion_tokens: tokens.out } }),
      );
      emit.push({ data: "[DONE]" });
    }
  }
  return { emit, state: null, usage };
};

ai.provider(SLUG).convertError = (ctx) => ({
  action: ctx.upstream.status >= 500 ? "fallback" : "fatal",
  code: "upstream_error",
  message: `fault: ${ctx.upstream.body?.fault?.reason ?? ctx.upstream.status}`,
});
