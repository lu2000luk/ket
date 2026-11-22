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
- `semantic/near_duplicates.json` (#167): a seed prompt and near-duplicate / unrelated prompts with their cosine
  similarity under `bench/mock-provider`'s bag-of-words embeddings (`embed=bow`) and the expected semantic-cache
  outcome at a threshold (04 §8.8). Asserted in `server/test/ket_web/ai_semantic_test.exs`.
- `guardrails/attacks.json` (#167): prompt-injection attacks and benign look-alikes for the built-in
  `prompt_injection_heuristic` rules, one attack only the classifier catches, and unsafe / safe texts for the
  `moderation` check (04 §14). `guardrails/mock_terms.json` lists what the mock's classifier (`guard=1`) and
  `/moderations` flag. Asserted in `server/test/ket/ai/guardrails_models_test.exs` and the semantic test above.
