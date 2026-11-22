# AI proxy fixtures

Handwritten golden fixtures for the passthrough scanner and usage extraction (04 §3.4, §5.5, §21), shaped after the
providers' documented wire formats. `just ai-smoke` (hand-run, never in CI, OD-72) writes live transcripts to
`live/<apiType>/` next to these and reports new event types or fields; refresh a fixture here from a transcript when
a provider changes its format.

- `stream/<format>.sse`: one complete stream per ingress format (`oa_chat`, `oa_resp`, `an_msg`, `gm_gen`). The
  expected usage and finish reason are asserted in `server/test/ket/ai/sse_scan_test.exs`.
- `realtime/<format>.jsonl`: one recorded realtime session per protocol (`oa_realtime` OpenAI Realtime GA events,
  `gm_live` Gemini Live messages), one line per frame `{"from": "client"|"server", "frame": {...}, "binary": true?}`.
  `bench/mock-provider` replays them (`KetMock.Realtime`) and `server/test/ket_web/ai_realtime_test.exs` asserts the
  frames, the usage (tokens and audio seconds) and that no audio payload reaches a stored body or a log.
