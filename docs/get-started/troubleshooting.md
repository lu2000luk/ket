# Troubleshooting

Problems you can hit while following the Get started pages, and how to fix them. Running Ket in production has
its own pages under [Hosting](../hosting/README.md).

## Ket does not start

- **`docker compose up --wait` fails or times out.** Read the reason in `docker compose logs ket`. A config error
  names the variable: `KET_SECRET_KEY_BASE` and `KET_CH_PASSWORD` must be set, and a value starting with
  `change-me` is rejected.
- **The readiness check stays down.** `curl http://127.0.0.1:9090/_health/ready` lists each check as `ok` or
  `down`, with a reason for the down ones: `clickhouse` means the ClickHouse container is not answering yet,
  `migrations` that the schema is still being applied. The [operations page](../hosting/operations.md) lists every
  check.
- **Check the host.** `docker compose exec ket /opt/ket/bin/ket-entry doctor` checks the config, the data
  directories, free disk and the databases, and says what to change.
- **Port 8080 is taken.** Set `KET_HTTP_HOST_PORT` in `.env` and open that port instead.

## I cannot sign in

- **No account.** `ket-entry admin create you@example.com --project app` creates it (the
  [quickstart](quickstart.md#4-create-your-account-and-first-project)).
- **Forgotten password.** Run it again with `--reset`: it sets a new password and signs the account out everywhere.
- **"No projects you can open".** The organization has no project yet: add one with `--project app` on the same
  command, or with the [`projects.create`](../reference/api/projects/projects.create.md) operation.

## An event does not show up

- **`401 unauthenticated`.** The key is wrong, revoked or expired. Public and secret keys belong to one
  environment: check that the key's environment is the one open in the dashboard.
- **`403 forbidden` from a browser.** The key has allowed origins and the page's origin is not one of them.
- **`200` but nothing in Live events.** The dashboard shows one environment at a time: switch to the key's. The
  answer's `rejected` list names events Ket dropped, with a code such as `name_too_long`.
- **Nothing from the browser SDK.** With `consent: "auto"` the SDK holds events until the visitor accepts where
  consent is required, and a visitor who declined sends nothing. `ket.debug(true)` logs what the SDK does.
- **`429 rate_limited`.** Public keys have a per-key and per-IP rate. The SDKs wait and retry on their own.

## A flag always returns its default

- **It is off in this environment.** A new flag is off everywhere; turn it on per environment.
- **It is not visible to client SDKs.** Browser and mobile SDKs receive only flags with **Visible to client SDKs**
  on. Server SDKs receive all of them.
- **The key does not exist in this project**, or the type does not match: a string read of a boolean flag returns
  the default with `TYPE_MISMATCH`. `getDetails` (browser) and `evaluate` (server) return the reason and error code.
- **The server SDK has no rules yet.** Reads before the first download return the default with `NOT_READY`;
  `await ket.flags.ready()` waits for them.
- **A rule needs a verified user.** With a public key and no user token, flags with server-side targeting or
  per-user overrides answer `UNVERIFIED`. Pass a [user token](sdks/README.md#user-tokens).

The flag's **Explain** tab shows, for a user you name, which rule served which variant and why.

## A script never runs

- **Not deployed here.** Saving creates a version; only **Deploy** makes it run in an environment. The script list
  shows where each script is deployed.
- **Wrong hook.** `events.event("signup")` runs for events named exactly `signup`. The [hook reference](../reference/hooks.md)
  lists every hook and what calls it.
- **It failed.** The script's **Invocations** tab lists every run with its status, logs and error. A call the
  script did not declare in `capabilities` fails there with the missing capability.
- **Locally first.** `ket scripts test` and `ket dev` run the same runtime on your machine;
  `ket scripts replay <inv_…> --env dev --local` runs a captured invocation through your local copy. See
  [Scripts troubleshooting](../scripts/troubleshooting.md) for script errors.
