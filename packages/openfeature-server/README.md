# @ket/openfeature-server

An [OpenFeature](https://openfeature.dev) server provider for Ket (05 §19), over the server client's local evaluation (`@ket/js/node` or `@ket/js/edge`). Peer dependency: `@openfeature/server-sdk` ^1.23.

```ts
import { init } from "@ket/js/node";
import { OpenFeature } from "@openfeature/server-sdk";
import { KetProvider } from "@ket/openfeature-server";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });
await OpenFeature.setProviderAndWait(new KetProvider(ket));
const flags = OpenFeature.getClient();
const on = await flags.getBooleanValue("new-checkout", false, { targetingKey: "u_42", plan: "pro" });
```

- Resolution goes through `ket.flags.evaluateAsync`, so server-locality flags work (at most 50 ms). Reads are Ket exposures.
- Types: boolean, string, number and object map to Ket's typed checks; a number read of an `integer` flag applies the integer check and a string read of an `enum` flag the member check (the default must be a member too, R-14). An object read needs an object value.
- Reasons are Ket's (they use OpenFeature's names: `TARGETING_MATCH`, `SPLIT`, `DEFAULT`, `DISABLED`, `STATIC`, …). `flagMetadata` carries `ruleId`, `flagVersion`, `flagId`, `experimentId`, `reasonDetail` and, for enum flags, `enum` (comma-joined).
- Errors: `FLAG_NOT_FOUND` → `FlagNotFoundError`, `TYPE_MISMATCH` → `TypeMismatchError`, `NOT_READY` → `ProviderNotReadyError`, `PARSE_ERROR` → `ParseError`, the rest (`NEEDS_REMOTE`, `REMOTE_TIMEOUT`, `REMOTE_ERROR`) → `GeneralError`; the SDK then returns the default with that error code.
- Context: `targetingKey` → `user.appId`, `anonymousId` → `user.anonymousId`; `group`, `device`, `app`, `ctx` and `stickyAssignments` pass through when they are objects; every other attribute is a user property (dates as ISO strings). `toKetContext` is exported.
- Lifecycle: `initialize` waits for the first rules (`initTimeoutMs`); without them the provider is in ERROR and emits READY when they arrive. Every rules update emits `ConfigurationChanged` with `flagsChanged`. `onClose` unsubscribes (shut the Ket client down yourself).
- `client.track(name, context, details)` sends a Ket event `name` for the context's user, `details` as properties.
