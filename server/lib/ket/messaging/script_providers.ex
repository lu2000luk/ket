defmodule Ket.Messaging.ScriptProviders do
  @moduledoc """
  Email providers registered by scripts (05 §11.4.1, R-28). A deployed `messaging.provider.send:<slug>` handler in
  an env is the registration: its `provider` hook option holds the definition the manifest extracted from
  `messaging.provider(slug, {label, configSchema})` (JS) or the `provider:` option in `hooks/0` (Elixir). A channel
  connection selects it with `provider: "script:<slug>"`.

    * `list/1` and `fetch/2`: the env's script providers for `channels.providers` and `channels.connect`, read from
      the installed handler registry (`Ket.Scripts.Dispatch`), so a provider disappears with its deployment.
    * `validate/3`: the connection's `config` against the provider's `configSchema` (`Ket.Integrations.Schema`
      value checks). `format: "ket-secret"` fields hold a project secret's name, never a value; script connections
      take no `secrets` (`secret_ct` stays NULL).
    * `send/2` (step 11 of the send pipeline, inside `Ket.Messaging.Jobs.Deliver`): runs the send hook with the
      `ProviderSendContext` (03 §7), every `ket-secret` field replaced by its `secrets.ref` URL
      (`https://ket-secret.invalid/<name>`), and maps the `ProviderSendResult` to `Ket.Messaging.Channels`' replies:
      `sent` → `{:ok, provider_message_id}` (plus `cost_micros`), `rejected` → `{:rejected, reason}` or
      `{:rejected, reason, suppress}`, `retry` → `{:retry, reason}`. A throw, a timeout, an invalid result or no
      deployed handler is a retry, never "sent" (fail-closed).
    * `callback/2`: runs `messaging.provider.callback:<slug>` with the raw request; `not_found` without a callback
      handler, `script_error` (500, the provider retries) when it fails.
    * `check_deploy/3` (a `Ket.Scripts.Deployments` deploy check): one slug has one script per env, so deploying a
      second script that registers a slug another script already provides is `conflict`.

  shortcut: `retryAfterMs` is advisory; the delivery job's backoff schedule (10 s, 1 min, 5 min, 30 min) applies. Event
  `ts` from a callback is not used: the delivery row records when Ket applied it.
  """
  alias Ket.Error
  alias Ket.Integrations.Schema
  alias Ket.Messaging.Connection
  alias Ket.Scripts.{Dispatch, HookUser}

  @prefix "script:"
  @send "messaging.provider.send:"
  @callback_hook "messaging.provider.callback:"
  @secret_ref "https://ket-secret.invalid/"
  @secret_name ~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/
  # the hook's max timeout (30 s) plus the dispatcher's slack
  @send_wait_ms 36_000
  @callback_wait_ms 12_000
  @max_reason 200

  @doc "Whether `provider` names a script provider (`script:<slug>`)."
  @spec script?(term()) :: boolean()
  def script?(provider), do: is_binary(provider) and String.starts_with?(provider, @prefix)

  @doc "The script providers deployed in `env_id`, for `channels.providers` (`source: \"script\"`)."
  @spec list(String.t()) :: [map()]
  def list(env_id) do
    case Dispatch.installed(env_id) do
      %{hooks: hooks} ->
        for %{hook: @send <> slug, handlers: [h | _]} <- hooks,
            %{} = d <- [h[:provider]],
            do: entry(slug, d, h.script, callback?(env_id, slug))

      nil ->
        []
    end
  end

  @doc "The provider spec of `script:<slug>` in `env_id` (shaped like `Ket.Messaging.Providers.fetch/1`)."
  @spec fetch(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def fetch(env_id, @prefix <> slug) do
    case definition(env_id, slug) do
      {d, script} ->
        e = entry(slug, d, script, callback?(env_id, slug))
        {:ok, Map.merge(e, %{name: e.provider, schema: e.config_schema})}

      nil ->
        {:error,
         Error.new(
           :invalid_input,
           "script provider #{slug} is not deployed in this environment (see channels.providers)",
           %{field: "provider"}
         )}
    end
  end

  def fetch(_env_id, provider),
    do:
      {:error,
       Error.new(:invalid_input, "unknown provider #{inspect(provider)}", %{field: "provider"})}

  defp definition(env_id, slug) do
    case Dispatch.handlers(env_id, @send <> slug) do
      [%{provider: %{} = d} = h | _] -> {d, h.script}
      _ -> nil
    end
  end

  defp callback?(env_id, slug), do: Dispatch.handlers(env_id, @callback_hook <> slug) != []

  defp entry(slug, d, script, callbacks?) do
    %{
      provider: @prefix <> slug,
      channel: "email",
      label: d["label"],
      source: "script",
      script: script,
      config_schema: schema(d),
      callbacks: callbacks?
    }
  end

  # `rate_per_s` is Ket's own (the delivery job's token bucket), next to the script's fields
  defp schema(d) do
    s = d["configSchema"] || %{}

    rate = %{
      "type" => "number",
      "exclusiveMinimum" => 0,
      "maximum" => 10_000,
      "description" => "most sends per second through this connection"
    }

    %{
      "type" => "object",
      "properties" => Map.put_new(s["properties"] || %{}, "rate_per_s", rate),
      "required" => s["required"] || []
    }
  end

  @doc """
  Validates a script connection's `config` against the provider's schema: no unknown fields, the required ones set,
  values of the declared types, `ket-secret` fields a project secret name. `secrets` must be empty.
  """
  @spec validate(map(), map(), map()) :: :ok | {:error, Error.t()}
  def validate(spec, config, secrets) do
    props = spec.schema["properties"]

    errors =
      if(secrets == %{},
        do: [],
        else: [
          %{
            path: "secrets",
            message:
              "script providers take no secrets: name a project secret in a ket-secret config field"
          }
        ]
      ) ++
        Enum.flat_map(config, &field(props, &1)) ++
        for(
          k <- spec.schema["required"],
          config[k] in [nil, ""],
          do: %{path: "config.#{k}", message: "required"}
        )

    if errors == [],
      do: :ok,
      else: {:error, Error.new(:invalid_input, "invalid connection settings", %{errors: errors})}
  end

  defp field(props, {k, v}) do
    case props do
      %{^k => %{"format" => "ket-secret"}} ->
        if is_binary(v) and Regex.match?(@secret_name, v),
          do: [],
          else: [%{path: "config.#{k}", message: "must be the name of a project secret"}]

      %{^k => %{} = p} ->
        if is_nil(v), do: [], else: Schema.value(p, v, "config.#{k}")

      _ ->
        [%{path: "config.#{k}", message: "unknown field"}]
    end
  end

  @doc "`config` with every `ket-secret` field replaced by its `secrets.ref` URL (03 §5.5)."
  @spec refs(map(), map()) :: map()
  def refs(config, schema) do
    props = schema["properties"] || %{}

    Map.new(config || %{}, fn
      {k, v} when is_binary(v) ->
        if props[k]["format"] == "ket-secret", do: {k, @secret_ref <> v}, else: {k, v}

      kv ->
        kv
    end)
  end

  # --- send --------------------------------------------------------------------------------------------------------

  @doc """
  Sends `msg` (the delivery's rendered message plus `delivery_id`, `user_id`, `category`, `topic`) through the
  connection's script provider; see the moduledoc for the replies.
  """
  @spec send(Connection.t(), map()) ::
          {:ok, String.t()}
          | {:ok, String.t(), map()}
          | {:retry, String.t()}
          | {:rejected, String.t()}
          | {:rejected, String.t(), String.t()}
  def send(%Connection{provider: @prefix <> slug} = c, msg) do
    ctx = fn -> send_ctx(c, slug, msg) end
    opts = [trigger_id: msg["delivery_id"] || Ket.ID.generate("dlv"), user: msg["user_id"]]

    c.env_id
    |> Dispatch.run(@send <> slug, ctx, opts)
    |> await(@send_wait_ms)
    |> send_result(slug, msg)
  end

  defp send_ctx(c, slug, msg) do
    %{
      connection: connection_ctx(c, slug),
      message: %{
        deliveryId: msg["delivery_id"],
        to: address(msg["to"]),
        from: address(msg["from"]) || from(c.config),
        replyTo: address(msg["reply_to"] || c.config["reply_to"]),
        subject: msg["subject"] || "",
        html: msg["html"],
        text: msg["text"],
        headers: Map.new(msg["headers"] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end),
        category: msg["category"],
        topic: msg["topic"],
        tags: List.wrap(msg["tags"])
      },
      user: if(is_binary(msg["user_id"]), do: HookUser.build(c.env_id, %{id: msg["user_id"]}))
    }
  end

  defp address(%{"email" => e} = a) when is_binary(e), do: %{email: e, name: a["name"]}
  defp address(e) when is_binary(e) and e != "", do: %{email: e, name: nil}
  defp address(_), do: nil

  defp from(%{"from" => e} = config) when is_binary(e), do: %{email: e, name: config["from_name"]}
  defp from(_config), do: nil

  defp send_result(:none, slug, _msg), do: {:retry, "script provider #{slug} is not deployed"}

  defp send_result({:ok, %{results: [r | _]}}, _slug, msg), do: map_send(r, msg)

  defp send_result({:ok, %{failures: [f | _]}}, slug, _msg),
    do: {:retry, "script provider #{slug} failed (#{f.status})"}

  defp send_result({:ok, _}, slug, _msg), do: {:retry, "script provider #{slug} returned nothing"}

  defp send_result({:error, %Error{details: d}}, slug, _msg),
    do: {:retry, "script provider #{slug} failed (#{d[:status] || "error"})"}

  defp send_result(_other, slug, _msg), do: {:retry, "script provider #{slug} timed out"}

  defp map_send(%{"status" => "sent"} = r, msg) do
    id = r["providerMessageId"] || msg["delivery_id"]

    case r["costMicros"] do
      n when is_integer(n) -> {:ok, id, %{cost_micros: n}}
      _ -> {:ok, id}
    end
  end

  defp map_send(%{"status" => "rejected", "reason" => reason} = r, _msg) do
    case r["suppress"] do
      s when s in ["hard_bounce", "invalid"] -> {:rejected, cut(reason), s}
      _ -> {:rejected, cut(reason)}
    end
  end

  defp map_send(%{"status" => "retry"} = r, _msg),
    do: {:retry, cut(r["reason"] || "the script provider asked to retry")}

  defp map_send(_r, _msg), do: {:retry, "the script provider returned an invalid result"}

  defp cut(s), do: s |> to_string() |> String.slice(0, @max_reason)

  # --- callback ----------------------------------------------------------------------------------------------------

  @doc """
  Runs the provider's callback hook with the raw request (`method`, `headers`, `query`, `body`): `{:ok, result}`
  (a valid `ProviderCallbackResult`), `not_found` without a callback handler, `script_error` when it fails.
  """
  @spec callback(Connection.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def callback(%Connection{provider: @prefix <> slug} = c, req) do
    ctx = fn -> callback_ctx(c, slug, req) end
    opts = [trigger_id: "#{c.id}:#{System.unique_integer([:positive])}"]

    case c.env_id
         |> Dispatch.run(@callback_hook <> slug, ctx, opts)
         |> await(@callback_wait_ms) do
      :none ->
        {:error, Error.new(:not_found, "this script provider has no callback handler")}

      {:ok, %{results: [r | _]}} ->
        {:ok, r}

      _ ->
        {:error, Error.new(:script_error, "the script provider's callback failed")}
    end
  end

  defp callback_ctx(c, slug, req) do
    %{
      connection: connection_ctx(c, slug),
      request: %{
        method: req[:method] || "POST",
        headers: req[:headers] || %{},
        query: req[:query] || %{},
        body: req[:body] || ""
      }
    }
  end

  defp connection_ctx(c, slug) do
    schema =
      case definition(c.env_id, slug) do
        {d, _} -> schema(d)
        nil -> %{}
      end

    %{id: c.id, name: c.name, config: refs(c.config, schema)}
  end

  defp await(%Task{} = t, ms) do
    case Task.yield(t, ms) || Task.shutdown(t, :brutal_kill) do
      {:ok, out} -> out
      _ -> {:error, :timeout}
    end
  end

  defp await(out, _ms), do: out

  # --- deploy check ------------------------------------------------------------------------------------------------

  @doc """
  `Ket.Scripts.Deployments` deploy check: `conflict` when another script of the env already registers a
  `messaging.provider.*` hook of the same slug (one handler per slug, 05 §11.4.1).
  """
  @spec check_deploy(map(), String.t(), [String.t()]) :: :ok | {:error, Error.t()}
  def check_deploy(%{env_id: env_id}, script_id, hook_ids) when is_binary(env_id) do
    taken =
      for id <- hook_ids,
          String.starts_with?(id, [@send, @callback_hook]),
          h <- Dispatch.handlers(env_id, id),
          h[:script_id] != script_id,
          do: {id, h.script}

    case taken do
      [] ->
        :ok

      [{id, other} | _] ->
        {:error,
         Error.new(
           :conflict,
           "#{id} is already registered by script #{other} in this environment: one script per provider slug",
           %{hook: id, script: other}
         )}
    end
  end

  def check_deploy(_target, _script_id, _hook_ids), do: :ok
end
