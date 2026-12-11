# OpenFeature

Ket is an [OpenFeature](https://openfeature.dev) provider, so code written against the OpenFeature SDKs reads Ket
flags without Ket-specific calls. Ket also answers the OpenFeature Remote Evaluation Protocol (OFREP) under
`/ofrep/`, for OpenFeature clients that speak it directly.

## Web

```sh
npm i @ket/js @ket/openfeature-web @openfeature/web-sdk
```

```ts
import { init } from "@ket/js";
import { KetWebProvider } from "@ket/openfeature-web";
import { OpenFeature } from "@openfeature/web-sdk";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
await OpenFeature.setContext({ targetingKey: "u_42" });
await OpenFeature.setProviderAndWait(new KetWebProvider(ket));
const on = OpenFeature.getClient().getBooleanValue("new-checkout", false);
```

The context's `targetingKey` becomes the Ket user (`identify`).

## Node

```sh
npm i @ket/js @ket/openfeature-server @openfeature/server-sdk
```

```ts
import { init } from "@ket/js/node";
import { KetProvider } from "@ket/openfeature-server";
import { OpenFeature } from "@openfeature/server-sdk";

const ket = init("ket_sk_…", { host: "https://ket.example.com" });
await OpenFeature.setProviderAndWait(new KetProvider(ket));
const flags = OpenFeature.getClient();
const on = await flags.getBooleanValue("new-checkout", false, { targetingKey: "u_42", plan: "pro" });
```

Evaluation is local, from the downloaded rules. `targetingKey` becomes `user.appId`; other attributes become user
properties.

## Go and Java

- Go: `ket.dev/go/openfeature`, over the Go SDK's local evaluation ([Go](go.md)).
- Java and Kotlin: `dev.ket.openfeature.KetProvider`, over `dev.ket:ket-server` ([JVM](jvm.md)).

Reasons, error codes and flag metadata (rule id, flag version, experiment id) map to OpenFeature's names. The
package READMEs ([web](../../../packages/openfeature-web/README.md),
[server](../../../packages/openfeature-server/README.md)) have the full mapping.
