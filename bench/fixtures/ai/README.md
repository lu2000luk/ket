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
