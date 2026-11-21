defmodule Ket.Config do
  @moduledoc """
  Boot config parse/validate (NimbleOptions), role set, redacted dump.

  `from_env/2` turns `KET_*` env vars into a validated keyword list that
  config/runtime.exs stores under `config :ket, :boot`. Errors are one line
  naming the var, what was expected and what was given.
  """
  use Boundary, deps: [], exports: []

  @roles ~w(edge api query ai scripts jobs state)a

  @schema [
    roles: [type: {:list, {:in, @roles}}, default: @roles],
    public_url: [type: {:or, [:string, nil]}],
    http_port: [type: :non_neg_integer, default: 8080],
    admin_port: [type: :non_neg_integer, default: 9090],
    secret_key_base: [type: {:or, [:string, nil]}],
    app_db_url: [type: {:or, [:string, nil]}],
    app_db_read_url: [type: {:or, [:string, nil]}],
    app_db_pool_size: [type: :pos_integer, default: 20],
    ch_url: [type: {:or, [:string, nil]}],
    ch_read_url: [type: {:or, [:string, nil]}],
    ch_cluster: [type: {:or, [:string, nil]}]
  ]

  # {key, env var, parser, required in prod?}
  @vars [
    {:roles, "KET_ROLES", :roles, false},
    {:public_url, "KET_PUBLIC_URL", :url, true},
    {:http_port, "KET_HTTP_PORT", :port, false},
    {:admin_port, "KET_ADMIN_PORT", :port, false},
    {:secret_key_base, "KET_SECRET_KEY_BASE", :secret, true},
    {:app_db_url, "KET_APP_DB_URL", :url, true},
    {:app_db_read_url, "KET_APP_DB_READ_URL", :url, false},
    {:app_db_pool_size, "KET_APP_DB_POOL_SIZE", :pos_int, false},
    {:ch_url, "KET_CH_URL", :url, true},
    {:ch_read_url, "KET_CH_READ_URL", :url, false},
    {:ch_cluster, "KET_CH_CLUSTER", :string, false}
  ]

  @secrets [:secret_key_base]
  @url_keys [:app_db_url, :app_db_read_url, :ch_url, :ch_read_url]

  @doc "Every role name, in canonical order."
  def roles, do: @roles

  @doc """
  Parses and validates env (a map of name => value). With `prod?: true`
  the secrets and connection URLs are required.
  """
  @spec from_env(%{optional(String.t()) => String.t()}, keyword) ::
          {:ok, keyword} | {:error, String.t()}
  def from_env(env, opts \\ []) do
    prod? = Keyword.get(opts, :prod?, false)

    with {:ok, parsed} <- parse_vars(env, prod?),
         {:ok, config} <- validate(parsed) do
      {:ok, Keyword.update!(config, :roles, &with_implied_state/1)}
    end
  end

  defp parse_vars(env, prod?) do
    Enum.reduce_while(@vars, {:ok, []}, fn {key, var, type, required?}, {:ok, acc} ->
      case env |> Map.get(var, "") |> String.trim() do
        "" when required? and prod? ->
          {:halt, {:error, "#{var}: required in production, but it is not set"}}

        "" ->
          {:cont, {:ok, acc}}

        raw ->
          handle_parsed(parse(type, raw), key, var, raw, acc)
      end
    end)
  end

  defp handle_parsed({:ok, value}, key, _var, _raw, acc) do
    {:cont, {:ok, [{key, value} | acc]}}
  end

  defp handle_parsed({:error, expected}, _key, var, raw, _acc) do
    {:halt, {:error, "#{var}: expected #{expected}, got #{inspect(raw)}"}}
  end

  defp parse(:roles, raw) do
    names = raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    valid = ["all" | Enum.map(@roles, &Atom.to_string/1)]

    cond do
      names == [] or Enum.any?(names, &(&1 not in valid)) ->
        {:error, "a comma list of " <> Enum.join(valid, ",")}

      "all" in names ->
        {:ok, @roles}

      true ->
        {:ok, Enum.map(names, &String.to_existing_atom/1)}
    end
  end

  defp parse(:port, raw) do
    case Integer.parse(raw) do
      {n, ""} when n in 0..65_535 -> {:ok, n}
      _ -> {:error, "an integer port between 0 and 65535"}
    end
  end

  defp parse(:pos_int, raw) do
    case Integer.parse(raw) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "a positive integer"}
    end
  end

  defp parse(:url, raw) do
    case URI.new(raw) do
      {:ok, %URI{scheme: s, host: h}} when is_binary(s) and h not in [nil, ""] -> {:ok, raw}
      _ -> {:error, "a URL like scheme://host[:port]/path"}
    end
  end

  defp parse(:secret, raw) do
    if byte_size(raw) >= 64, do: {:ok, raw}, else: {:error, "at least 64 bytes"}
  end

  defp parse(:string, raw), do: {:ok, raw}

  defp validate(parsed) do
    case NimbleOptions.validate(parsed, @schema) do
      {:ok, config} ->
        {:ok, Keyword.merge(Keyword.new(@vars, fn {k, _, _, _} -> {k, nil} end), config)}

      {:error, %NimbleOptions.ValidationError{} = e} ->
        {:error, Exception.message(e)}
    end
  end

  # state defaults on with edge or scripts (plan D19).
  defp with_implied_state(roles) do
    if Enum.any?(roles, &(&1 in [:edge, :scripts])),
      do: Enum.uniq(roles ++ [:state]),
      else: roles
  end

  @doc "Config with secrets masked, safe to log or serve."
  @spec redact(keyword) :: keyword
  def redact(config) do
    Enum.map(config, fn
      {k, v} when k in @secrets and not is_nil(v) -> {k, "[REDACTED]"}
      {k, v} when k in @url_keys and is_binary(v) -> {k, redact_url(v)}
      kv -> kv
    end)
  end

  defp redact_url(url) do
    case URI.parse(url) do
      %URI{userinfo: info} = uri when is_binary(info) ->
        user = info |> String.split(":", parts: 2) |> hd()
        URI.to_string(%{uri | userinfo: user <> ":[REDACTED]"})

      _ ->
        url
    end
  end
end
