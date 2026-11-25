# Mock LLM provider

`lib/ket_mock_provider.ex` (`KetMock.Provider`) answers every built-in apiType's wire format (OpenAI Chat and
Responses, Anthropic Messages, Gemini generateContent / streamGenerateContent SSE), the other model kinds (embeddings,
rerank, images, TTS as chunked bytes, STT, OpenRouter decisions) and an async video job mode, with fixed tokens and
configurable TTFT, chunk count, chunk rate, chunk size, error injection and mid-stream failure (04 §19, §21). It has
no dependency beyond Plug and Bandit and never calls a real provider (OD-72).

- Server tests load it with `Code.require_file/2` (`server/test/ket_web/ai_proxy_test.exs`); `think=1` and `tools=1` make it answer reasoning and a tool call in every format (the translation tests of #74).
- The AI plugins (#163, 04 §25.2) test against it too (`server/test/ket_web/ai_plugins_test.exs`): it serves the
  search-provider APIs of the `web` plugin (Exa, Tavily, Serper `POST /search`, SearXNG `GET /search`, Brave
  `GET /res/v1/web/search`), answers a chosen text with the `content` header knob (malformed JSON for healing,
  markdown links for citations), and serves a fixture's `upstream_responses` one per request (the healing re-ask).
  The native-search and healing golden fixtures are `bench/fixtures/ai/kinds/plugin_*.json`.
- The agent eval suite (#114, 07 §6) replays its cassettes through it: `x-mock-cassette: <case id>` answers each
  OpenAI Chat turn with the matching line of `bench/agent-evals/cassettes/<case id>.jsonl` (see
  `bench/agent-evals/README.md`).
- Load scenarios run it standalone on the load machine: `elixir bench/mock-provider/run.exs --port 19400`, then
  `bench/k6/ai_proxy_mock.js` and `bench/k6/ai_stream_mock.js` (see `bench/k6/README.md`).

- The agent eval suite (07 §6, `server/test/agent_eval/`) replays `bench/agent-evals/cassettes/<case>.jsonl` with the
  `x-mock-cassette` header, one recorded answer per turn (see `bench/agent-evals/README.md`).

Knobs come from `x-mock-<name>` headers (put them in the provider's static `headers`) or from `;name=value` suffixes
on the model id, e.g. `mock/gpt;chunks=20;chunk_ms=100;ttft=200`. The module doc lists them.
