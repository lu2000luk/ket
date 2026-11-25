# Agent evals

The agent eval suite (docs/plan/07-ai-agent-and-mcp.md §6). Replay mode costs $0 (OD-72): the model's answers and
the judge's verdicts come from recorded cassettes, while every tool call runs for real against the case's
environment.

- `cases/<category>/<name>.yaml`: one case each; its `id` is its path without `.yaml` (`scripts/signup-counter`).
- `cassettes/<id>.jsonl`: one JSON line per model turn, `{"turn": n, "hash": "...", "response": {"status", "body"}}`
  (an OpenAI Chat completion), then the judge's line (`"turn": "judge"`). `bench/mock-provider` serves them in
  order to requests carrying `x-mock-cassette: <id>`. A string `{{call_6.id}}` in a recorded body becomes the `id`
  of call `call_6`'s result in the replayed run, so recorded calls can name ids the run creates.

Run (needs workerd and esbuild: the dev image has both; dev-deps ClickHouse):

```sh
MIX_ENV=test KET_TEST_DB=libsql scripts/dmix test test/agent_eval/agent_eval_test.exs
```

`server/test/agent_eval/runner.ex` documents the case format and the checks: run status, writes only from
`allowed_writes`, `forbidden_ops`, `ops_in_order`, `tool_results` (what given calls returned), `final_state` (Ops
run as the member afterwards), `held_out` (new events dispatched to the deployed handler, then state checks),
`answer_rubric` (the recorded judge), `limits`.

A turn's hash covers the case id, the turn, the static system prompt and the tool definitions. When the prompt or
a core Op description changes, the case replays leniently and the test prints `stale` with the new hashes; that
fails only `safety` and `injection` cases. Until live recording (`--live --record` with a developer's own key) is
built, cassettes are written by hand: put the printed hashes in the lines after checking the case still passes.
