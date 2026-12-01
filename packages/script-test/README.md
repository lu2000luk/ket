`@ket/script-test` (03 §15.3): test Ket scripts in a local workerd (the CLI's) with node:test.

```ts nocheck needs @ket/script-test and its globals
import { fixtures, invoke, mockFetch } from "@ket/script-test";
test("server crash pages discord", async () => {
  const fetches = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
  const r = await invoke("crash.report", fixtures.crash({ client: "server" }), { secrets: { alertsWebhook: "https://discord.com/api/webhooks/1/x" } });
  expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
  expect(fetches.calls[0].body).toContain("SERVER CRASHED");
});
```

`ket scripts test` runs every `*.test.ts` with `--import @ket/script-test/globals` (`test`, `describe`, hooks,
`expect`), each file testing its sibling script. API: `invoke`, `mockFetch`, `mockConnector`, `mockOp`, `mockKv`,
`kv`, `fixtures`, `configure`, `reset`, `stop`, `expect`. Tests: `pnpm --filter @ket/script-test test` (the four
owner examples of 03 §8 run here).

A handler declared with `hook({ deps: [...] })` runs every time here (the hook output cache, 03 §6.4, is a server
thing), but with the same read-only bridge as on the server: writes, `events.trigger`, jobs, offers, journeys and
non-GET/HEAD `net.fetch` fail with `read_only_cached_hook`.
