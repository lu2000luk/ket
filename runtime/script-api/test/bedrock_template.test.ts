import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, test } from "vitest";

// The shipped Bedrock Converse `custom` provider template (templates/ai-providers/bedrock-converse.js, 04 §25.6):
// its conversion hooks run against a stub `ai.provider()` registry, checked on handwritten Converse fixtures.

// biome-ignore lint/suspicious/noExplicitAny: the template's hooks take loosely typed ctx objects
type Hooks = Record<string, (ctx: any) => any>;

function load(): Hooks {
  const hooks: Hooks = {};
  const src = readFileSync(
    fileURLToPath(new URL("../../../templates/ai-providers/bedrock-converse.js", import.meta.url)),
    "utf8",
  );
  const ai = { provider: (slug: string) => (slug === "bedrock" ? hooks : {}) };
  new Function("ai", src)(ai);
  return hooks;
}

const model = { kind: "chat", upstreamModel: "anthropic.claude-3-5-haiku-20241022-v1:0" };

describe("Bedrock Converse template", () => {
  test("OpenAI Chat to Converse: system, merged turns, tools, inference config", () => {
    const h = load();
    const req = h.convertRequest({
      clientFormat: "openai.chat",
      model,
      request: {
        stream: false,
        headers: {},
        body: {
          model: "bedrock/x",
          max_tokens: 100,
          temperature: 0.2,
          stop: "END",
          messages: [
            { role: "system", content: "be brief" },
            { role: "user", content: "hi" },
            {
              role: "user",
              content: [
                { type: "text", text: "see" },
                { type: "image_url", image_url: { url: "data:image/png;base64,iVBORw0KGgo=" } },
              ],
            },
            {
              role: "assistant",
              content: null,
              tool_calls: [
                { id: "t1", type: "function", function: { name: "f", arguments: '{"a":1}' } },
              ],
            },
            { role: "tool", tool_call_id: "t1", content: "42" },
          ],
          tools: [{ type: "function", function: { name: "f", parameters: { type: "object" } } }],
          tool_choice: "required",
        },
      },
    });

    expect(req.url).toBe("/model/anthropic.claude-3-5-haiku-20241022-v1%3A0/converse");
    expect(req.headers.authorization).toBe("Bearer {{apiKey}}");
    expect(req.body).toEqual({
      system: [{ text: "be brief" }],
      messages: [
        {
          role: "user",
          content: [
            { text: "hi" },
            { text: "see" },
            { image: { format: "png", source: { bytes: "iVBORw0KGgo=" } } },
          ],
        },
        {
          role: "assistant",
          content: [{ toolUse: { toolUseId: "t1", name: "f", input: { a: 1 } } }],
        },
        { role: "user", content: [{ toolResult: { toolUseId: "t1", content: [{ text: "42" }] } }] },
      ],
      inferenceConfig: { maxTokens: 100, temperature: 0.2, stopSequences: ["END"] },
      toolConfig: {
        tools: [
          {
            toolSpec: {
              name: "f",
              description: undefined,
              inputSchema: { json: { type: "object" } },
            },
          },
        ],
        toolChoice: { any: {} },
      },
    });
  });

  test("Converse answers become OpenAI chat completions with usage", () => {
    const h = load();
    const out = h.convertResponse({
      clientFormat: "openai.chat",
      model,
      upstream: {
        status: 200,
        headers: {},
        body: {
          output: {
            message: {
              role: "assistant",
              content: [
                { text: "Hello" },
                { toolUse: { toolUseId: "t2", name: "g", input: { b: 2 } } },
              ],
            },
          },
          stopReason: "tool_use",
          usage: { inputTokens: 12, outputTokens: 3, totalTokens: 15 },
        },
      },
    });

    expect(out.usage).toMatchObject({ inputTokens: 12, outputTokens: 3 });
    expect(out.body.choices[0]).toEqual({
      index: 0,
      message: {
        role: "assistant",
        content: "Hello",
        tool_calls: [{ id: "t2", type: "function", function: { name: "g", arguments: '{"b":2}' } }],
      },
      finish_reason: "tool_calls",
    });
    expect(out.body.usage).toEqual({ prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 });
  });

  test("Anthropic Messages clients round-trip", () => {
    const h = load();
    const req = h.convertRequest({
      clientFormat: "anthropic.messages",
      model,
      request: {
        stream: false,
        headers: {},
        body: { system: "be brief", max_tokens: 50, messages: [{ role: "user", content: "hi" }] },
      },
    });
    expect(req.body).toEqual({
      system: [{ text: "be brief" }],
      messages: [{ role: "user", content: [{ text: "hi" }] }],
      inferenceConfig: { maxTokens: 50 },
    });

    const out = h.convertResponse({
      clientFormat: "anthropic.messages",
      model,
      upstream: {
        status: 200,
        headers: {},
        body: {
          output: { message: { role: "assistant", content: [{ text: "Hi!" }] } },
          stopReason: "end_turn",
          usage: { inputTokens: 5, outputTokens: 2 },
        },
      },
    });
    expect(out.body).toMatchObject({
      type: "message",
      content: [{ type: "text", text: "Hi!" }],
      stop_reason: "end_turn",
      usage: { input_tokens: 5, output_tokens: 2 },
    });
  });

  test("errors: auth is fatal, throttling and 5xx fall back", () => {
    const h = load();
    const verdict = (status: number, message = "x") =>
      h.convertError({ upstream: { status, headers: {}, body: { message } } });
    expect(verdict(403).code).toBe("provider_auth_failed");
    expect(verdict(429).action).toBe("fallback");
    expect(verdict(503).action).toBe("fallback");
    expect(verdict(400, "Input is too long").code).toBe("context_length_exceeded");
    expect(verdict(400).action).toBe("fatal");
  });
});
