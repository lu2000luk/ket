# Custom AI provider templates

Conversion scripts for `custom` AI providers (docs/plan/04-ai-proxy.md §4.4, roadmap #84). Each template is
`<id>.ts` (a js script with the `ai.provider(SLUG)` hooks) plus `<id>.fixtures.json`, which holds
`ai_providers.simulate_convert` inputs and the output they must produce. The server compiles both into
`Ket.AI.Templates`, and the `ai_providers.templates` Op returns them.

| Template | Upstream | Secrets | Client formats |
|---|---|---|---|
| `vertex-ai` | Vertex AI (`https://<region>-aiplatform.googleapis.com/v1/projects/<project>/locations/<region>`) | `VERTEX_SERVICE_ACCOUNT` (service-account JSON key, or a ready access token) | gemini.generate, anthropic.messages, openai.chat |
| `bedrock-sigv4` | Bedrock Runtime with IAM credentials (`https://bedrock-runtime.<region>.amazonaws.com`) | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN` | anthropic.messages, openai.chat, openai.responses |

Use one:

1. Create a js script from the source, set its `SLUG` to your provider's slug, and deploy it.
2. Set the project secrets.
3. Run `ai_providers.create` with `preset: "<id>"`, `script_id`, and the `base_url` placeholders filled in.
4. Check it with `ai_providers.simulate_convert` and a fixture's `input`.

If you have a Bedrock API key, use the `bedrock-mantle-*` or `bedrock-runtime-*` presets instead. They need no
script. Azure OpenAI needs no script either: use the `azure-openai` preset.

Tests: `pnpm --filter @ket/script-test test`. They run every fixture in workerd (`test/ai-templates.test.ts`).
