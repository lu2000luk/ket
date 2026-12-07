defmodule Ket.Hooks.API do
  @moduledoc """
  What an Elixir hook gets as its third argument (03 §13): the bridge's operations as direct function calls, bound
  to the invocation's environment, with the same op catalog, capability checks, hook allowlist and per-invocation
  limits as a JS script (`Ket.Scripts.Bridge.Catalog`, 03 §5.4).

  `call(api, "user.kv.get", %{"user" => "usr_…", "keys" => ["plan"]})` returns `{:ok, data}` or
  `{:error, %Ket.Error{}}` (code `invalid_input`, `not_found`, `forbidden_capability`, `quota_exceeded`,
  `unavailable`, ...). Under `elixir_hooks.test` the API is a dry run: writes (ops whose capability is a `:write`
  one, and `net.fetch`) are not performed but captured as `would_do` and answer `{:ok, nil}`; reads run.

  Being trusted code, a hook may also call any Ket function directly (R-1); this struct is the supported surface.
  """
  alias Ket.Alerts.Channels

  @enforce_keys [:env_id, :hook]
  defstruct [
    :env_id,
    :project_id,
    :org_id,
    :hook,
    :script,
    :invocation_id,
    :idempotency_key,
    :deadline_mono_ms,
    dry_run: false,
    call: nil,
    log: nil
  ]

  @type t :: %__MODULE__{}

  @doc "Runs bridge op `op` with `args` (a map with string keys) for this invocation."
  @spec call(t(), String.t(), map()) :: {:ok, term()} | {:error, Ket.Error.t()}
  def call(%__MODULE__{call: fun}, op, args) when is_function(fun, 2) and is_map(args),
    do: fun.(op, args)

  def call(%__MODULE__{call: fun}, _op, _args) when is_function(fun, 2),
    do: {:error, Ket.Error.new(:invalid_input, "args must be a map")}

  def call(%__MODULE__{}, _op, _args),
    do: {:error, Ket.Error.new(:unavailable, "this invocation has no bridge")}

  @doc """
  `utils.discordWebhook` for Elixir hooks (03 §8 example 3): posts `msg` (Discord's field names: `content`,
  `allowed_mentions`, `embeds`, ...) with `files` (`[{name, content}]`, multipart `files[n]` beside
  `payload_json`) to `url_ref` (a secret ref `https://ket-secret.invalid/<name>`, so the URL never enters the hook,
  or a plain URL) through the `net.fetch` bridge op. Returns the op's result (status, headers, body) or its error.
  """
  @spec discord_webhook(t(), String.t(), map(), [{String.t(), iodata()}]) ::
          {:ok, term()} | {:error, Ket.Error.t()}
  def discord_webhook(api, url_ref, msg, files \\ []) do
    {type, body} = Channels.discord_body(msg, files)

    call(api, "net.fetch", %{
      "url_ref" => url_ref,
      "method" => "POST",
      "headers" => %{"content-type" => type},
      "body_b64" => Base.encode64(IO.iodata_to_binary(body))
    })
  end

  @doc """
  `utils.notify` for Elixir hooks (12 §2.5): sends `msg` (`title`, `text`, `severity`, `url`, `dedup_key`) through
  the `notification_channel` integration named `integration` (the `notify.send` bridge op). `{:ok, %{ok: true}}`,
  `{:ok, %{ok: false, error: msg}}` when the channel refused it, or the bridge error.
  """
  @spec notify(t(), String.t(), map()) :: {:ok, term()} | {:error, Ket.Error.t()}
  def notify(api, integration, msg),
    do:
      call(
        api,
        "notify.send",
        msg |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("integration", integration)
      )

  @doc """
  The plaintext of a project secret in the invocation's environment (bridge op `secrets.get`, scrubbed from the
  invocation's logs). `ref_or_name` is a secret ref `https://ket-secret.invalid/<name>` (how a script email
  provider's `ket-secret` config fields arrive, 05 §11.4.1) or the bare name. Prefer passing the ref to
  `net.fetch`, which substitutes it outside the hook.
  """
  @spec secret(t(), String.t()) :: {:ok, String.t()} | {:error, Ket.Error.t()}
  def secret(api, "https://ket-secret.invalid/" <> name), do: secret(api, name)

  def secret(api, name) when is_binary(name) do
    case call(api, "secrets.get", %{"name" => name}) do
      {:ok, %{value: v}} -> {:ok, v}
      {:ok, %{"value" => v}} -> {:ok, v}
      {:ok, _} -> {:error, Ket.Error.new(:unavailable, "secrets.get returned no value")}
      {:error, _} = e -> e
    end
  end

  @doc "Adds a line (`level` :debug | :info | :warn | :error) to the invocation's logs (500 lines, 4 KB each)."
  @spec log(t(), atom(), iodata()) :: :ok
  def log(%__MODULE__{log: fun}, level, message) when is_function(fun, 2) do
    fun.(level, IO.iodata_to_binary(message))
    :ok
  end

  def log(%__MODULE__{}, _level, _message), do: :ok

  @doc "Milliseconds left before the invocation's deadline (0 when past it)."
  @spec remaining_ms(t()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{deadline_mono_ms: nil}), do: 0

  def remaining_ms(%__MODULE__{deadline_mono_ms: d}),
    do: max(d - System.monotonic_time(:millisecond), 0)
end
