defmodule Ket.Integrations.Kind do
  @moduledoc """
  One integration kind (12 §2.3): a module compiled into Ket and listed in `Ket.Integrations.Kinds`.

  - `meta/0`: `%{title, category, description}` plus optional `inbound` (`[scheme: atom, signature_header: s,
    timestamp_header: s, secret_key: s, oversize: :trigger]`: the kind receives requests, so an install gets a
    `Ket.Webhooks.Incoming` endpoint verified under that scheme; `secret_key` names the credential the vendor signs with,
    instead of a secret Ket makes), `docs` (a path under `docs/`) and `vendor` (the company an install sends data to, for
    the sub-processor list; shipped kinds have theirs in `Ket.Integrations.Vendors`). `category` groups the dashboard list:
    `notifications`, `automation`, `observability`, `analytics`, `crashes`, `status`, `backups`, `forges`, `forms`,
    `esign`, `ai`, `testing`.
  - `config_schema/0`: a JSON Schema object (string keys) of the install's settings; properties with
    `"writeOnly": true` are credentials (stored in the vault, never returned), the rest is `config`. Supported
    keywords are those of `Ket.Integrations.Schema`. A string credential may be a secret ref
    (`https://ket-secret.invalid/<NAME>`), resolved from the project (or org) secrets when the install is used.
  - `capabilities/0`: what the kind can provide (`Ket.Integrations.capabilities/0`); an install turns on a subset.
  - `test/2`: one check with the given (maybe unsaved) install: send a test notification, query `up`, list one page.
    `{:ok, details}` (a JSON map shown to the caller) or `{:error, message}` (short, secrets masked).
  - `health/2`: the periodic check; `:skip` when the kind has no cheap check (status then follows real use);
    `{:degraded, message}` when it answers but something drifted (the install shows `degraded`, not `failing`).
  - optional `validate/2`: checks beyond the schema on create, update and test (`{:error, message}` refuses the
    settings with that message, e.g. Bitbucket app passwords).
  - optional `deliver/3` (notification channels and sinks: `message` = `%{title, text, severity, url, dedup_key,
    action}`), `receive/3` (a verified inbound request: `%{headers, body, received_at, verified}`), `sync/3` (one
    import run: `%{kind: :sync | :backfill, params, cursor}` → `{:ok, stats, new_cursor}`), `query/3`
    (`data_source` passthrough) and `annotate/3` (`annotation_sink`: one `Ket.Integrations.Annotations` one-off
    payload; rows go through `Ket.Integrations.Annotations.push/1`).
  - optional `poll_interval_s/2` (`config`, the names of the credentials that are set): how often the minute tick
    starts a `sync` run, nil for never; `sync/3` keeps `pulled_at` (ms) in its cursor. An install whose last run is
    three intervals old is `degraded`.
  - optional `heartbeat/2` (`status_target`): sends Ket's health `%{up?, text, ping_ms}` to the other tool
    (`Ket.Integrations.Jobs.Heartbeat`), at most every `config["push_interval_s"]`.
  - optional `poll_ms/1` (polling analytics imports, 12 §9.2): how often a `sync` run starts by itself, from the
    install's config. Its live and backfill runs may overlap in time, so `sync/3` returns only the cursor keys it
    owns (`polled_at` in ms after a live poll), and may answer `{:more, stats, cursor, seconds}` to end a slice of
    a long run and continue it later.

  The install a callback gets: `%{id, name, kind, org_id, project_id, env_id, provides, config, credentials, cursor}`
  with the env's override merged in and secret refs resolved (`Ket.Integrations.resolved/2`).
  """

  @type install :: %{
          required(:id) => String.t() | nil,
          required(:name) => String.t(),
          required(:kind) => String.t(),
          required(:org_id) => String.t(),
          required(:project_id) => String.t() | nil,
          required(:env_id) => String.t() | nil,
          required(:provides) => [String.t()],
          required(:config) => map(),
          required(:credentials) => map(),
          required(:cursor) => map()
        }

  @callback meta() :: map()
  @callback config_schema() :: map()
  @callback capabilities() :: [String.t()]
  @callback test(install(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback health(install(), keyword()) ::
              :ok | :skip | {:degraded, String.t()} | {:error, String.t()}
  @callback validate(map(), map()) :: :ok | {:error, String.t()}
  @callback deliver(install(), map(), keyword()) :: :ok | {:error, String.t()}
  @callback receive(install(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback sync(install(), map(), keyword()) ::
              {:ok, map(), map()}
              | {:more, map(), map(), non_neg_integer()}
              | {:error, String.t()}
  @callback poll_ms(map()) :: pos_integer()
  @callback query(install(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback annotate(install(), map(), keyword()) :: :ok | {:error, String.t()}
  @callback poll_interval_s(map(), [String.t()]) :: pos_integer() | nil
  @callback heartbeat(install(), %{up?: boolean(), text: String.t(), ping_ms: non_neg_integer()}) ::
              :ok | {:error, String.t()}
  @doc """
  What this install takes of the forward rules (21 §5.2), for a kind that is neither `otlp` nor an observability
  kind: `traces`, `logs`, `metrics`, `events`, `alerts`.
  """
  @callback forward_signals(%{:id => String.t(), optional(atom()) => term()}) :: [String.t()]
  @doc """
  Sends one batch of the forward rules (`Ket.Otel.Forward.Item.request/2`); `credentials["headers"]` holds the hop
  header. The answers of `Ket.Otel.Export.send_now/4`.
  """
  @callback forward(install(), String.t(), map()) ::
              :ok | :skip | {:retry, non_neg_integer() | nil} | {:error, String.t()}
  @optional_callbacks deliver: 3,
                      receive: 3,
                      sync: 3,
                      query: 3,
                      annotate: 3,
                      validate: 2,
                      poll_interval_s: 2,
                      heartbeat: 2,
                      poll_ms: 1,
                      forward_signals: 1,
                      forward: 3
end
