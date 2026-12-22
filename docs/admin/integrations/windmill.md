# Windmill

Windmill scripts, flows and HTTP routes can handle Ket's hooks and receive its alerts. See
[external scripts](../../scripts/external-scripts.md) for the request, answers and retries.

## Connect

1. In Windmill, create a script from the [template below](#script) and a secret variable with the signing secret.
2. Open the script's webhook details and create a webhook-specific token. It can only run that script; to run several
   scripts from one integration, use a token of a user who may run them all.
3. In Ket, **Settings → Integrations → Add integration → Windmill**.

| Setting | Meaning |
|---|---|
| Windmill URL (`base_url`) | `https://app.windmill.dev` or your own server. An address in a private network works, `localhost` does not |
| Workspace ID (`workspace`) | the id in the webhook's URL |
| Token (credential) | sent as `Authorization: Bearer` |
| Signing secret (credential) | the value of the Windmill variable: at least 16 characters, such as the output of `openssl rand -hex 32` |
| Previous signing secret (credential) | signs too while set, to change the secret without a gap |
| Script path for alerts (`alert_route`) | the script that receives [alerts](n8n.md#alerts) |

4. Create an external script with that integration, what it runs and its path:

| `target` | `path` | Ket calls |
|---|---|---|
| `script` | `f/ket/orders` | `/api/w/<workspace>/jobs/run/p/f/ket/orders` |
| `flow` | `f/ket/orders_flow` | `/api/w/<workspace>/jobs/run/f/f/ket/orders_flow` |
| `route` | `ket/orders` | `/api/r/ket/orders` |

The job id Windmill answers is kept as the invocation's run id in the tool.

## Script

Ket asks Windmill for the unparsed body (`raw_string`) and the three signature headers, which arrive as arguments. In
Python:

```python
import base64
import hashlib
import hmac
import json
import time

import wmill


def main(raw_string: str, webhook_id: str, webhook_timestamp: str, webhook_signature: str):
    secret = wmill.get_variable("f/ket/signing_secret")
    key = base64.b64decode(secret[6:]) if secret.startswith("whsec_") else secret.encode()
    signed = f"{webhook_id}.{webhook_timestamp}.{raw_string}".encode()
    expected = "v1," + base64.b64encode(hmac.new(key, signed, hashlib.sha256).digest()).decode()
    if not any(hmac.compare_digest(expected, s) for s in webhook_signature.split(" ")):
        raise Exception("Not signed by Ket")
    if abs(time.time() - int(webhook_timestamp)) > 300:
        raise Exception("Too old")

    request = json.loads(raw_string)["data"]
    print(request["hook"], request["ctx"])
```

A flow takes the same four inputs: use the script as its first step. An HTTP route does not get these arguments; give
it an API key or signature check of its own in Windmill.

## Answer a journey node

What the script or flow returns is the answer; Ket calls `run_wait_result` for it:

```python
return {"port": "high", "data": {"score": 9}}
```

A `route` must be set to answer synchronously.

## Licence

Windmill's core is [AGPL-3.0](https://github.com/windmill-labs/windmill/blob/main/LICENSE), with some enterprise
features under a commercial licence. Ket only calls it over HTTP.
