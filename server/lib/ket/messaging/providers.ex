defmodule Ket.Messaging.Providers do
  @moduledoc """
  The built-in providers of the v1 channels (05 §11.4): per provider its channel, label, the `config` fields
  (non-secret, stored as is) and the `secrets` fields (write-only, sealed in `Ket.Vault`), which of them are
  required, and the callback verification it supports. `config_schema/1` is the JSON Schema the connection form and
  `channels.providers` show (secret fields are `writeOnly`).

  | provider | config | secrets | callback check |
  |---|---|---|---|
  | `ses` | region, from, from_name, reply_to, configuration_set, topic_arn, host | access_key, secret | SNS message signature |
  | `postmark` | from, from_name, reply_to, message_stream, base_url | api_key, webhook_user, webhook_password | basic auth |
  | `resend` | from, from_name, reply_to, base_url | api_key, webhook_secret | Svix (Standard Webhooks) |
  | `sendgrid` | from, from_name, reply_to, base_url | api_key, webhook_public_key | ECDSA event webhook signature |
  | `mailgun` | domain, from, from_name, reply_to, base_url | api_key, webhook_signing_key | HMAC of timestamp + token |
  | `smtp` | relay, port, tls, ssl, auth, username, from, from_name, reply_to | password | — |
  | `webhook` | endpoint_id (a `Ket.Webhooks` endpoint of the env or org) | — | — |
  | `slack` | channel (with a bot token) | url (incoming webhook) or token | — |
  | `discord` | — | url (webhook) | — |

  Every provider also takes `rate_per_s` (the per-connection send rate, default unlimited). Script providers
  (`script:<slug>`, 05 §11.4.1) are registered by deployed scripts: `resolve/2` and `validate/4` hand them to
  `Ket.Messaging.ScriptProviders`.
  """
  alias Ket.Error
  alias Ket.Messaging.ScriptProviders

  @email ~w(from from_name reply_to)
  @common ~w(rate_per_s)

  @providers %{
    "ses" => %{
      channel: "email",
      label: "Amazon SES",
      config: ~w(region configuration_set topic_arn host) ++ @email,
      required: ~w(region from),
      secrets: ~w(access_key secret),
      required_secrets: ~w(access_key secret),
      callbacks: true
    },
    "postmark" => %{
      channel: "email",
      label: "Postmark",
      config: ~w(message_stream base_url) ++ @email,
      required: ~w(from),
      secrets: ~w(api_key webhook_user webhook_password),
      required_secrets: ~w(api_key),
      callbacks: true
    },
    "resend" => %{
      channel: "email",
      label: "Resend",
      config: ~w(base_url) ++ @email,
      required: ~w(from),
      secrets: ~w(api_key webhook_secret),
      required_secrets: ~w(api_key),
      callbacks: true
    },
    "sendgrid" => %{
      channel: "email",
      label: "SendGrid",
      config: ~w(base_url) ++ @email,
      required: ~w(from),
      secrets: ~w(api_key webhook_public_key),
      required_secrets: ~w(api_key),
      callbacks: true
    },
    "mailgun" => %{
      channel: "email",
      label: "Mailgun",
      config: ~w(domain base_url) ++ @email,
      required: ~w(domain from),
      secrets: ~w(api_key webhook_signing_key),
      required_secrets: ~w(api_key),
      callbacks: true
    },
    "smtp" => %{
      channel: "email",
      label: "SMTP",
      config: ~w(relay port tls ssl auth username) ++ @email,
      required: ~w(relay from),
      secrets: ~w(password),
      required_secrets: [],
      callbacks: false
    },
    "webhook" => %{
      channel: "webhook",
      label: "Webhook",
      config: ~w(endpoint_id),
      required: ~w(endpoint_id),
      secrets: [],
      required_secrets: [],
      callbacks: false
    },
    "slack" => %{
      channel: "slack",
      label: "Slack",
      config: ~w(channel),
      required: [],
      secrets: ~w(url token),
      required_secrets: [],
      callbacks: false
    },
    "discord" => %{
      channel: "discord",
      label: "Discord",
      config: [],
      required: [],
      secrets: ~w(url),
      required_secrets: ~w(url),
      callbacks: false
    }
  }

  @descriptions %{
    "region" => "AWS region, e.g. eu-west-1",
    "configuration_set" => "SES configuration set (event publishing to SNS)",
    "topic_arn" => "only accept SNS callbacks of this topic",
    "host" => "SES endpoint URL override",
    "relay" => "SMTP server host name",
    "base_url" => "API base URL override (EU regions, proxies)",
    "message_stream" => "Postmark message stream (default outbound)",
    "domain" => "Mailgun sending domain",
    "from" => "sender address",
    "from_name" => "sender display name",
    "reply_to" => "reply-to address",
    "port" => "SMTP port (default 587, 465 with ssl)",
    "tls" => "STARTTLS: always, never or if_available (default)",
    "ssl" => "implicit TLS (port 465)",
    "auth" => "SMTP AUTH: always, never or if_available (default)",
    "username" => "SMTP user",
    "endpoint_id" => "webhook endpoint (`whk_`) that receives the messages",
    "channel" => "Slack channel id (with a bot token)",
    "rate_per_s" => "most sends per second through this connection",
    "access_key" => "AWS access key id",
    "secret" => "AWS secret access key",
    "api_key" => "provider API key",
    "webhook_user" => "basic-auth user of the Postmark webhook",
    "webhook_password" => "basic-auth password of the Postmark webhook",
    "webhook_secret" => "Resend webhook signing secret (whsec_…)",
    "webhook_public_key" => "SendGrid signed event webhook verification key (base64)",
    "webhook_signing_key" => "Mailgun HTTP webhook signing key",
    "password" => "SMTP password",
    "url" => "incoming webhook URL",
    "token" => "bot token"
  }

  @addr ~r/\A[^\s<>@,;"\r\n]+@[^\s<>@,;"\r\n]+\z/

  @doc "Channels a send can use (topics may also name `in_app`)."
  @spec channels() :: [String.t()]
  def channels, do: ~w(email webhook slack discord in_app)

  @doc "Built-in provider names."
  @spec names() :: [String.t()]
  def names, do: @providers |> Map.keys() |> Enum.sort()

  @doc "The provider spec of `name`."
  @spec fetch(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def fetch(name) do
    case @providers do
      %{^name => p} ->
        {:ok, Map.put(p, :name, name)}

      _ ->
        {:error,
         Error.new(:invalid_input, "unknown provider #{inspect(name)}", %{field: "provider"})}
    end
  end

  @doc "The spec of `name` in `env_id`: a built-in provider, or a script provider deployed there (`script:<slug>`)."
  @spec resolve(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def resolve(env_id, "script:" <> _ = name), do: ScriptProviders.fetch(env_id, name)
  def resolve(_env_id, name), do: fetch(name)

  @doc "Every built-in provider for `channels.providers`: name, channel, label, config schema, callbacks."
  @spec list() :: [map()]
  def list do
    for name <- names() do
      {:ok, p} = fetch(name)

      %{
        provider: name,
        channel: p.channel,
        label: p.label,
        source: "builtin",
        config_schema: config_schema(p),
        callbacks: p.callbacks
      }
    end
  end

  @doc "JSON Schema of a provider's `config` and `secrets` fields (secrets `writeOnly`)."
  @spec config_schema(map()) :: map()
  def config_schema(p) do
    props =
      Map.new(p.config ++ @common, &{&1, field_schema(&1, false)})
      |> Map.merge(Map.new(p.secrets, &{&1, field_schema(&1, true)}))

    %{"type" => "object", "properties" => props, "required" => p.required ++ p.required_secrets}
  end

  defp field_schema(f, secret?) do
    base =
      case f do
        "port" ->
          %{"type" => "integer", "minimum" => 1, "maximum" => 65_535}

        "ssl" ->
          %{"type" => "boolean"}

        "rate_per_s" ->
          %{"type" => "number", "exclusiveMinimum" => 0, "maximum" => 10_000}

        t when t in ["tls", "auth"] ->
          %{"type" => "string", "enum" => ~w(always never if_available)}

        e when e in ["from", "reply_to"] ->
          %{"type" => "string", "format" => "email"}

        _ ->
          %{"type" => "string"}
      end

    base
    |> Map.put("description", Map.get(@descriptions, f, f))
    |> then(&if(secret?, do: Map.put(&1, "writeOnly", true), else: &1))
  end

  @doc """
  Validates a connection's `config` and `secrets` for provider `p`; `partial: true` (an update) does not require
  fields already stored (`stored_secrets`: the secret keys that are set).
  """
  @spec validate(map(), map(), map(), keyword()) :: :ok | {:error, Error.t()}
  def validate(p, config, secrets, opts \\ [])

  def validate(%{source: "script"} = p, config, secrets, _opts),
    do: ScriptProviders.validate(p, config, secrets)

  def validate(p, config, secrets, opts) do
    stored = opts[:stored_secrets] || []

    errors =
      unknown(config, p.config ++ @common, "config") ++
        unknown(secrets, p.secrets, "secrets") ++
        missing(config, p.required, "config") ++
        missing(Map.merge(Map.new(stored, &{&1, true}), secrets), p.required_secrets, "secrets") ++
        Enum.flat_map(config, &check_field/1) ++
        Enum.flat_map(secrets, &check_secret/1) ++ one_of(p.name, secrets, stored)

    if errors == [],
      do: :ok,
      else: {:error, Error.new(:invalid_input, "invalid connection settings", %{errors: errors})}
  end

  defp unknown(map, allowed, where) do
    for k <- Map.keys(map),
        k not in allowed,
        do: %{path: "#{where}.#{k}", message: "unknown field"}
  end

  defp missing(map, required, where) do
    for k <- required, map[k] in [nil, ""], do: %{path: "#{where}.#{k}", message: "required"}
  end

  defp one_of("slack", secrets, stored) do
    if Enum.any?(~w(url token), &(secrets[&1] not in [nil, ""] or &1 in stored)),
      do: [],
      else: [%{path: "secrets.url", message: "url or token required"}]
  end

  defp one_of(_, _, _), do: []

  defp check_field({k, v}) when k in ["from", "reply_to"],
    do: if(is_binary(v) and Regex.match?(@addr, v), do: [], else: bad(k, "an email address"))

  defp check_field({"port", v}),
    do: if(is_integer(v) and v in 1..65_535, do: [], else: bad("port", "1..65535"))

  defp check_field({"ssl", v}), do: if(is_boolean(v), do: [], else: bad("ssl", "a boolean"))

  defp check_field({"rate_per_s", v}),
    do:
      if(is_number(v) and v > 0 and v <= 10_000, do: [], else: bad("rate_per_s", "0 < n ≤ 10000"))

  defp check_field({k, v}) when k in ["tls", "auth"],
    do:
      if(v in ~w(always never if_available),
        do: [],
        else: bad(k, "always, never or if_available")
      )

  defp check_field({k, v}) when k in ["base_url", "host"] do
    case URI.new(to_string(v)) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and h not in [nil, ""] -> []
      _ -> bad(k, "an http(s) URL")
    end
  end

  defp check_field({"relay", v}),
    do:
      if(is_binary(v) and Regex.match?(~r/\A[A-Za-z0-9.-]{1,253}\z/, v),
        do: [],
        else: bad("relay", "a host name")
      )

  defp check_field({k, v}),
    do:
      if(is_binary(v) and byte_size(v) <= 500,
        do: [],
        else: bad(k, "a string of at most 500 bytes")
      )

  defp check_secret({k, v}) do
    if is_binary(v) and byte_size(v) in 1..8_192,
      do: [],
      else: [%{path: "secrets.#{k}", message: "a string of 1..8192 bytes"}]
  end

  defp bad(k, what), do: [%{path: "config.#{k}", message: "must be #{what}"}]
end
