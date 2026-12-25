# HTTP workflow

Kind `workflow`: any HTTPS endpoint can handle Ket's hooks and receive its alerts, for example your own service, a
serverless function or a workflow tool with a webhook trigger. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## Connect

**Settings → Integrations → Add integration → HTTP workflow**:

| Setting | Meaning |
|---|---|
| URL (`url`) | an `https://` address. A script may name another `url` on the same origin |
| Signing secret (credential) | at least 16 characters; `whsec_…` for a Standard Webhooks library |
| Previous signing secret (credential) | signs too while set, to change the secret without a gap |
| Auth header name and value, or username and password | sent with every request |
| URL for alerts (`alert_route`) | the endpoint that receives [alerts](n8n.md#alerts) |

## Check the signature

Any [Standard Webhooks library](https://github.com/standard-webhooks/standard-webhooks/tree/main/libraries) works. In
Node.js without one, with `headers` a `Headers` object:

```js
import { createHmac, timingSafeEqual } from "node:crypto";

export function verify(headers, body, secret) {
  const id = headers.get("webhook-id");
  const time = headers.get("webhook-timestamp");
  const key = secret.startsWith("whsec_") ? Buffer.from(secret.slice(6), "base64") : secret;
  const mac = createHmac("sha256", key).update(`${id}.${time}.${body}`).digest("base64");
  const expected = Buffer.from(`v1,${mac}`);
  const signed = (headers.get("webhook-signature") ?? "")
    .split(" ")
    .map((s) => Buffer.from(s))
    .some((s) => s.length === expected.length && timingSafeEqual(s, expected));
  if (!signed || !(Math.abs(Date.now() / 1000 - Number(time)) < 300)) throw new Error("Not signed by Ket");
  return JSON.parse(body);
}
```

Pass the body as it arrived, before any JSON parsing. Answer with a 2xx once the work is queued, and use `webhook-id`
to drop a delivery you already handled: a durable hook is sent again when the answer is lost.
