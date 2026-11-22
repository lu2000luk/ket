# AI proxy fixtures

Handwritten golden fixtures for the passthrough scanner and usage extraction (04 §3.4, §5.5, §21), shaped after the
providers' documented wire formats. `just ai-smoke` (hand-run, never in CI, OD-72) writes live transcripts to
`live/<apiType>/` next to these and reports new event types or fields; refresh a fixture here from a transcript when
a provider changes its format.

- `stream/<format>.sse`: one complete stream per ingress format (`oa_chat`, `oa_resp`, `an_msg`, `gm_gen`). The
  expected usage and finish reason are asserted in `server/test/ket/ai/sse_scan_test.exs`.
- `openrouter_models.json` / `openrouter_models_v2.json`: OpenRouter `GET /api/v1/models` bodies (04 §6.1) that
  `bench/mock-provider` serves at `…/models` (`?catalog=v2` for the second: one price change, one model removed, one
  added). `server/test/ket/ai/catalog_test.exs` syncs from them and asserts the normalized rows and price history.
- `kinds/<apiType>_<kind>.json`: golden cases for the non-chat endpoints (04 §24.2, #140): `client_request` (the
  test adds `model`), the `upstream_request` Ket must send (`path`, decoded `body`), the `upstream_response`
  (`status`, `body`) that `bench/mock-provider` answers with when the provider has the static header
  `x-mock-fixture: <name>`, the `client_response`, and the normalized `usage` plus `usage_estimated` the request event
  must carry. `provider` (`api_type`, `base_path`, `settings`) and `catalog` (an override for the model) set the case
  up. Asserted in `server/test/ket_web/ai_kinds_test.exs`.
- `realtime/<format>.jsonl`: one recorded realtime session per protocol (`oa_realtime` OpenAI Realtime GA events,
  `gm_live` Gemini Live messages), one line per frame `{"from": "client"|"server", "frame": {...}, "binary": true?}`.
  `bench/mock-provider` replays them (`KetMock.Realtime`) and `server/test/ket_web/ai_realtime_test.exs` asserts the
  frames, the usage (tokens and audio seconds) and that no audio payload reaches a stored body or a log.
- `kinds/*_images*.json` (04 §24.3, #141): the image cases; a translated answer has no `created` in
  `client_response` (Ket stamps its own), `calls` is how many upstream requests the case makes (Google `n`),
  `cost_variant` the event's unit-price key. Asserted in `server/test/ket_web/ai_images_test.exs`.
