# @ket/openfeature-web

An [OpenFeature](https://openfeature.dev) web provider for Ket (05 §19), over the `@ket/js` browser client. Peer dependency: `@openfeature/web-sdk` ^1.10.

```ts
import { init } from "@ket/js";
import { OpenFeature } from "@openfeature/web-sdk";
import { KetWebProvider } from "@ket/openfeature-web";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
await OpenFeature.setContext({ targetingKey: "u_42" });
await OpenFeature.setProviderAndWait(new KetWebProvider(ket));
OpenFeature.getClient().getBooleanValue("new-checkout", false);
```

- Static context paradigm: values are evaluated by Ket for the client's user and read synchronously (`ket.flags.getDetails`, an exposure per read). The context's `targetingKey` becomes the client's user: `initialize` and `onContextChange` call `ket.identify(targetingKey)` when it differs (`reset()` when it is removed), then re-evaluate (`flags.refresh()`); the SDK shows RECONCILING meanwhile. Other attributes are not sent unless `new KetWebProvider(ket, { setPersonProperties: true })`, which passes them as person properties on `identify`.
- Types: a read whose flag value has another type gives the default with `TYPE_MISMATCH`; `FLAG_NOT_FOUND`, `NOT_READY` and other Ket error codes map as in `@ket/openfeature-server`. Reasons and `flagMetadata` (`ruleId`, `flagVersion`, `flagId`, `experimentId`, `reasonDetail`) are Ket's.
- Events: every flag change of the client (stream `changed`, a refresh) emits `ConfigurationChanged` with that key.
- `client.track(name, details)` is `ket.track(name, details)`.
