# n8n

n8n workflows can handle Ket's hooks and receive its alerts. [The Ket nodes](#the-ket-nodes) set everything up from
n8n; the Webhook node does it by hand, also on an n8n without community nodes. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## The Ket nodes

In n8n, **Settings → Community nodes → Install**, package `@ket/n8n-nodes-ket`. It has two nodes and the credential
**Ket API**:

| Field | Value |
|---|---|
| Ket URL | such as `https://ket.example.com` |
| API Key | a secret key of the environment (**Settings → API keys**), or a [service account token](../keys.md) for several environments |
| Organization, Project and Environment ID | `org_…`, `prj_…` and `env_…`, as the dashboard and the API show them |
| Signing Secret | only for the trigger: a random text of 16 characters or more, such as the output of `openssl rand -hex 32`. When the integration `n8n` exists in Ket, its signing secret |

### Ket

| Resource | Operations |
|---|---|
| Event | capture, get many |
| User | identify, get, get many, set properties |
| User Store | get, get many, set, increment, delete |
| Flag | get, get many, set state |
| Incident | get many, acknowledge, resolve |
| Script | deploy, run a scheduled job |
| Insight | run, get many |

An AI Agent node can use it as a tool. For anything else use the HTTP Request node with the same credential and the
[REST API](../../reference/api/README.md).

### Ket Trigger

Pick the hooks and publish the workflow. The node then

1. adds the integration `n8n` to the project when there is none, with this server's address and the signing secret,
2. creates an [external script](../../scripts/external-scripts.md) named after the workflow and deploys it to the
   credential's environment.

Unpublishing deletes the script with its versions; the integration stays. n8n also does this when you publish a
change: the script is replaced, and events that fire in between do not start the workflow. The node checks the signature and age of
every request and answers 401 to anything else.

- **Execute workflow** in the editor sends one request: the latest matching event, or a sample. That test script is
  never deployed, so real events do not reach the editor.
- `journeys.node` waits for the workflow: its last node returns one item such as
  `{ "port": "high", "data": { "score": 9 } }`. Give that hook a trigger of its own; *Respond to Webhook* does not
  work with this trigger.
- In an environment that needs approvals the workflow is published, but starts only when a second member approves the
  deploy request. The n8n log says so.
  This includes every published change, and the workflow does not start until then. [Connect by hand](#connect-by-hand)
  to keep the old version running.
- Ket can send an event again when n8n's answer is lost. Every attempt has the same `delivery_id`: where a repeat does
  harm, add a **Remove Duplicates** node after the trigger, operation **Remove Items Processed in Previous
  Executions**, value `{{ $json.delivery_id }}`.
- An editor test that gets no request failed on the way: the n8n log has the reason.
- Several n8n servers on one project need an integration each: set **Integration Name** in the trigger's options.
  When the integration has another server's address, the n8n log warns with both addresses.
- n8n needs an address Ket can reach (`WEBHOOK_URL`), and the default `N8N_ENDPOINT_WEBHOOK`.

The key needs `projects:read`, `scripts:read`, `scripts:write`, `scripts:deploy` and `integrations:read`, plus `integrations:write`
to add the integration, `events:read` to test with a real event and `scripts:grant` for **Include Personal Data**.

To change the signing secret, set the new one in the integration with the old one as the previous secret, change the
credential in n8n, then clear the previous secret.

## Connect by hand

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
