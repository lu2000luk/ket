# n8n

n8n workflows can handle Ket's hooks and receive its alerts through their Webhook node. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## Connect

1. In n8n, add a **Webhook** node: method `POST`, a path such as `ket/orders`, **Respond: Immediately**, and turn on
   the option **Raw Body**. Publish the workflow.
2. In Ket, **Settings → Integrations → Add integration → n8n**.

| Setting | Meaning |
|---|---|
| n8n URL (`base_url`) | the address up to `/webhook`, e.g. `https://n8n.example.com`. An address in a private network works, `localhost` does not |
| Signing secret (credential) | signs every request: a random text such as the output of `openssl rand -hex 32` |
| Previous signing secret (credential) | signs too while set, to change the secret without a gap |
| Auth header name and value, or username and password | for a Webhook node with Header Auth or Basic Auth |
| Webhook path for alerts (`alert_route`) | the workflow that receives [alerts](#alerts) |

3. Create an external script with that integration and the Webhook node's path.

Header Auth on the Webhook node already keeps strangers out. Check the signature as well when others can read the
traffic or the n8n credentials.

## Check the signature

Add three nodes after the Webhook node:

| Node | Settings |
|---|---|
| **Extract from File** | Operation **Extract From Text File**, input binary field `data` |
| **Crypto** | Action **Hmac**, type `SHA256`, encoding `BASE64`, property name `signature`, the signing secret as the HMAC secret, and the value below |
| **Code** | the code below |

Value of the Crypto node:

```text
{{ $('Webhook').first().json.headers['webhook-id'] }}.{{ $('Webhook').first().json.headers['webhook-timestamp'] }}.{{ $json.data }}
```

Code node (JavaScript, run once for all items):

```js
const headers = $('Webhook').first().json.headers;
const expected = 'v1,' + $input.first().json.signature;
const same = (a, b) => {
  let diff = a.length ^ b.length;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i % b.length);
  return diff === 0;
};
const age = Math.abs(Date.now() / 1000 - Number(headers['webhook-timestamp']));
const signed = String(headers['webhook-signature']).split(' ').some((s) => same(expected, s));
if (!signed || !(age < 300)) throw new Error('Not signed by Ket');
return [{ json: JSON.parse($('Extract from File').first().json.data) }];
```

The next node gets the request as `$json`: `$json.data.hook`, `$json.data.ctx`. The Crypto node uses the secret as
text, so do not use a `whsec_` secret here.

## Answer a journey node

Set the Webhook node to **Respond: Using 'Respond to Webhook' Node** and end the workflow with **Respond to Webhook**,
**Respond With: JSON**:

```json
{ "port": "high", "data": { "score": 9 } }
```

The workflow has `timeout_ms` to answer, at most 30 seconds by default.

## Test

**Send test** in the script's Test panel calls the published workflow. Turn on **n8n test URL** to call the workflow
open in the n8n editor: click **Listen for test event** there first. n8n waits 120 seconds for one request.

## Alerts

With `alert_route` set, the integration also receives [alerts](../alerts.md) and `utils.notify` messages, signed the
same way:

```json
{
  "type": "ket.notification",
  "timestamp": "2026-11-30T10:00:00Z",
  "data": {
    "action": "trigger",
    "title": "Checkout errors above 2 %",
    "text": "…",
    "severity": "error",
    "url": "https://ket.example.com/…",
    "dedup_key": "…"
  }
}
```

`action` is `trigger` or `resolve`, with the same `dedup_key` for both.

## Licence

n8n is under its [Sustainable Use License](https://github.com/n8n-io/n8n/blob/master/LICENSE.md), which is not an open
source licence; it allows internal business use. Ket only calls it over HTTP.
