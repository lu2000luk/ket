# Node-RED

Node-RED flows can handle Ket's hooks and receive its alerts through their **http in** node. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## Connect

1. Import the [flow below](#flow) in Node-RED (**Menu → Import**), set the environment variable
   `KET_SIGNING_SECRET` and deploy it.
2. In Ket, **Settings → Integrations → Add integration → Node-RED**.

| Setting | Meaning |
|---|---|
| Node-RED URL (`base_url`) | e.g. `https://nodered.example.com`. An address in a private network works, `localhost` does not |
| HTTP node root (`http_node_root`) | `httpNodeRoot` of `settings.js`, default `/` |
| Signing secret (credential) | the value of `KET_SIGNING_SECRET`: at least 16 characters, such as the output of `openssl rand -hex 32` |
| Previous signing secret (credential) | signs too while set, to change the secret without a gap |
| Username and password (credential) | when `settings.js` sets `httpNodeAuth` |
| Webhook path for alerts (`alert_route`) | the URL of the **http in** node that receives [alerts](n8n.md#alerts) |

3. Create an external script with that integration and the path `ket/orders`.

## Flow

The flow takes `POST /ket/orders`, checks the signature and the time, answers `202` at once and passes the request on
as `msg.payload`. Connect your nodes to the first output of **Check signature**. An unsigned request gets `401`.

```json
[
  { "id": "ketin00000000001", "type": "http in", "name": "Ket", "url": "/ket/orders", "method": "post", "upload": false, "skipBodyParsing": true, "swaggerDoc": "", "x": 130, "y": 100, "wires": [["ketfn00000000001"]] },
  { "id": "ketfn00000000001", "type": "function", "name": "Check signature", "func": "const h = msg.req.headers;\nconst key = env.get('KET_SIGNING_SECRET') || '';\nconst secret = key.startsWith('whsec_') ? Buffer.from(key.slice(6), 'base64') : key;\nconst mac = crypto.createHmac('sha256', secret)\n  .update(`${h['webhook-id']}.${h['webhook-timestamp']}.`).update(msg.payload).digest('base64');\nconst expected = Buffer.from(`v1,${mac}`);\nconst signed = String(h['webhook-signature']).split(' ').map((s) => Buffer.from(s))\n  .some((s) => s.length === expected.length && crypto.timingSafeEqual(s, expected));\nconst age = Math.abs(Date.now() / 1000 - Number(h['webhook-timestamp']));\nif (!key || !signed || !(age < 300)) {\n  msg.statusCode = 401;\n  msg.payload = '';\n  return [null, msg];\n}\nmsg.payload = JSON.parse(msg.payload.toString());\nreturn [msg, null];", "outputs": 2, "timeout": 0, "noerr": 0, "initialize": "", "finalize": "", "libs": [{ "var": "crypto", "module": "crypto" }], "x": 310, "y": 100, "wires": [["ketac00000000001"], ["ketno00000000001"]] },
  { "id": "ketac00000000001", "type": "http response", "name": "Accepted", "statusCode": "202", "headers": {}, "x": 520, "y": 80, "wires": [] },
  { "id": "ketno00000000001", "type": "http response", "name": "Refused", "statusCode": "", "headers": {}, "x": 520, "y": 120, "wires": [] }
]
```

**Do not parse the body** (`skipBodyParsing`) on the **http in** node keeps the exact bytes the signature covers. The
function loads `crypto` in its **Setup** tab, which needs `functionExternalModules: true` in `settings.js` (Node-RED's
own settings file has it). Otherwise add `crypto: require("crypto")` to `functionGlobalContext` and start the function
with `const crypto = global.get("crypto");`.

## Answer a journey node

Send the answer to the **http response** node instead of the `202`, with `msg.payload` as the result:

```js
msg.statusCode = 200;
msg.payload = { port: "high", data: { score: 9 } };
return msg;
```

## Licence

Node-RED is [Apache-2.0](https://github.com/node-red/node-red/blob/master/LICENSE).
