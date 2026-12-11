# What Ket is

Ket is one self-hosted server for product analytics, crash reporting, feedback and surveys, feature flags and
experiments, an AI gateway, messaging and growth tools. Your own JavaScript runs inside it, next to the data, as
hooks. Everything Ket does is an API: the dashboard, the REST API, the MCP server and the built-in agent call the
same operations.

## How an install is organised

| Level | What it holds | Example |
|---|---|---|
| Install | one Ket server or cluster that you run; one owner | `https://ket.example.com` |
| Organization | members, roles, API keys, SSO, integrations shared by its projects | `acme` |
| Project | one product: its flags, scripts (a git repository), insights and dashboards | `app` |
| Environment | an isolated copy of the data of a project: events, users, crashes, flag targeting | `dev`, `prod` |

Data never crosses environments. A flag is defined once per project and targeted per environment; a script is
written once per project and deployed per environment.

## Keys

| Key | Prefix | Where it lives | What it can do |
|---|---|---|---|
| Public key | `ket_pk_` | browsers and mobile apps; it is public | send events, crashes and feedback; read client-visible flags |
| Secret key | `ket_sk_` | your servers only | the above for any user, plus flag rules for local evaluation, computed values and user data |
| Personal token | `ket_pat_` | you: the `ket` CLI, scripts in CI | the REST API and MCP with your own role |
| Service account token | `ket_sat_` | CI and other machines | the REST API and MCP with only the grants you give it |

Public and secret keys belong to one environment. Tokens belong to the organization. A user id sent with a
public key is a claim; a [user token](sdks/README.md#user-tokens) minted by your backend or a secret key
proves it.

## One hostname

Ket serves everything on one public URL and routes by path: `/i/` ingest, `/f/` flags, `/c/` computed values and
user data, `/ai/` the AI gateway, `/api/` REST, `/mcp` MCP, and the dashboard for everything else. A second port
(`9090`) serves health checks and metrics and stays private. [Architecture](architecture.md) has the details.

## Who it is for

Ket is self-hosted only. One owner runs an install; every member of it is a trusted admin. The end users of your
apps are not trusted: everything they send is checked, rate limited and kept to their own environment. There is
no Ket cloud: the Ket project never receives your data.

## What to read next

- [Quickstart](quickstart.md): run it.
- [Features tour](features.md): what each part does.
- [Hosting](../hosting/README.md): production installs, backends, backups and upgrades.
