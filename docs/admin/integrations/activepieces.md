# Activepieces

Activepieces flows can handle Ket's hooks and receive its alerts through the **Catch Webhook** trigger. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## Connect

1. In Activepieces, start a flow with **Webhook → Catch Webhook**. Set **Authentication** to **Header Auth** with a
   header name such as `X-Ket-Key` and a random value, then publish the flow and copy its URL.
2. In Ket, **Settings → Integrations → Add integration → Activepieces**.

| Setting | Meaning |
|---|---|
| Activepieces URL (`base_url`) | `https://cloud.activepieces.com` or your own server. An address in a private network works, `localhost` does not |
| Signing secret (credential) | signs every request: at least 16 characters, such as the output of `openssl rand -hex 32` |
| Previous signing secret (credential) | signs too while set, to change the secret without a gap |
| Auth header name and value (credential) | the ones of the trigger |
| Catch Webhook URL for alerts (`alert_route`) | the flow that receives [alerts](n8n.md#alerts) |

3. Create an external script with that integration and the Catch Webhook URL, without `/sync` or `/test`.

## Check the signature

The trigger's own **HMAC** authentication covers the body alone, not the id and time Ket signs, so check it in a
**Code** step after the trigger. Its inputs:

| Input | Value |
|---|---|
| `headers` | the trigger's `headers` |
| `rawBody` | the trigger's `rawBody` |
| `secret` | the signing secret |

```ts
type Inputs = { headers: Record<string, string>; rawBody: string; secret: string };

export const code = async ({ headers, rawBody, secret }: Inputs) => {
  const bytes = (b64: string) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
  const text = new TextEncoder();
  const raw = secret.startsWith("whsec_") ? bytes(secret.slice(6)) : text.encode(secret);
  const key = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, [
    "verify",
  ]);
  const signed = text.encode(`${headers["webhook-id"]}.${headers["webhook-timestamp"]}.${rawBody}`);
  const age = Math.abs(Date.now() / 1000 - Number(headers["webhook-timestamp"]));
  for (const s of headers["webhook-signature"].split(" ")) {
    const ok = await crypto.subtle.verify("HMAC", key, bytes(s.replace("v1,", "")), signed);
    if (ok && age < 300) return JSON.parse(rawBody);
  }
  throw new Error("Not signed by Ket");
};
```

The step's output is the request: `data.hook`, `data.ctx`. A server that runs code steps without Web Crypto (an
execution mode with `isolated-vm`) cannot run this step; rely on the header there.

## Answer a journey node

Add **Webhook → Return Response** with a JSON body:

```json
{ "port": "high", "data": { "score": 9 } }
```

Ket adds `/sync` to the URL so that Activepieces waits for that step. No answer in time counts as a `timeout`.

## Licence

Activepieces' community edition is [MIT](https://github.com/activepieces/activepieces/blob/main/LICENSE); its `ee`
folders have their own licence.
