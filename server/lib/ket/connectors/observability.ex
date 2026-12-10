defmodule Ket.Connectors.Observability do
  @moduledoc """
  What the `prometheus`, `loki` and `tempo` connector kinds share (12 §7.2).

  Settings are those of the `http` kind (`base_url`, `headers`, `health_path`, `tls`) plus `tenant`, sent as
  `X-Scope-OrgID` (Loki, Tempo and Mimir multi-tenancy). Credentials: `bearer_token`, or `username` + `password`
  (basic auth; Grafana Cloud: the instance id and an access-policy token), or secret `headers`. Every call is a GET
  through `Ket.Connectors.HTTP` (egress guard, pinned address, the caller's timeout, 4 MiB reply cap) and its JSON
  reply is decoded here; a reply over the cap is an error, not a cut result.

  Kind ops take their arguments in one of three shapes, so scripts, the app API and the dashboard agree:
  `{args: [first, opts]}` (a script's `client.method(first, opts)`), `{sql, params}` (a script's
  `client.query(expr, opts)`, which the runtime sends as `sql.query`) or a flat object (`{query, start, end,
  step}`). Times are unix seconds (numbers; values above 1e11 are read as milliseconds) or ISO 8601 strings.
  """
  alias Ket.Connectors.HTTP
  alias Ket.Error

  @tenant ~r/\A[A-Za-z0-9_.\-|]{1,200}\z/
  @max_query 16_384

  @doc "The host the egress guard resolves (the base URL's)."
  def host(settings), do: HTTP.host(settings)

  @doc "Checks settings and credentials: the http kind's rules plus `tenant`."
  def validate(settings, creds) do
    case settings["tenant"] do
      nil -> HTTP.validate(Map.delete(settings, "tenant"), creds)
      t when is_binary(t) -> tenant(t, settings, creds)
      _ -> {:error, "settings.tenant must be a string"}
    end
  end

  defp tenant(t, settings, creds) do
    if t =~ @tenant,
      do: HTTP.validate(Map.delete(settings, "tenant"), creds),
      else: {:error, "settings.tenant is 1..200 letters, digits, _ . - or |"}
  end

  @doc """
  A pool-free `cfg` for `settings` and `credentials` (an integration install, `Ket.Integrations`): the egress guard
  allows private ranges (R-1) and the connectors' `allow_hosts`; TLS follows `settings.tls`.
  """
  def cfg(settings, credentials) do
    %{
      ip: nil,
      host: host(settings),
      settings: settings,
      credentials: credentials || %{},
      tls: settings["tls"],
      private_network: true,
      allow_hosts:
        :ket |> Application.get_env(Ket.Connectors, []) |> Keyword.get(:allow_hosts, [])
    }
  end

  @doc """
  GET `path` with `query` (an object, lists repeat the key): `{:ok, decoded JSON}` for a 2xx reply, an `Error`
  otherwise (400/422: `invalid_input` with the upstream message; 401/403: `connector_error`, authentication).
  """
  def get(cfg, path, query, opts) do
    headers =
      case cfg.settings["tenant"] do
        nil -> %{}
        t -> %{"X-Scope-OrgID" => t}
      end

    payload = %{"method" => "GET", "path" => path, "query" => query, "headers" => headers}

    case HTTP.query(cfg, "request", payload, Map.put(opts, :access, :read)) do
      {:ok, %{truncated: true}} ->
        {:error,
         Error.new(:connector_error, "the reply is larger than 4 MiB; narrow the query", %{
           reason: "reply_too_large"
         })}

      {:ok, %{status: s, body: body}} when s in 200..299 ->
        decode(body)

      {:ok, %{status: s, body: body}} ->
        {:error, upstream(s, body)}

      other ->
        other
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, data} -> {:ok, data}
      {:error, _} -> {:error, Error.new(:connector_error, "the reply is not JSON")}
    end
  end

  defp decode(_body), do: {:error, Error.new(:connector_error, "the reply is not JSON")}

  defp upstream(s, _body) when s in [401, 403],
    do:
      Error.new(:connector_error, "authentication failed (HTTP #{s})", %{
        reason: "unauthorized",
        status: s
      })

  defp upstream(s, body) do
    msg = message(body)
    code = if s in [400, 422], do: :invalid_input, else: :connector_error
    Error.new(code, "HTTP #{s}#{if msg != "", do: ": " <> msg, else: ""}", %{status: s})
  end

  # Prometheus/Loki: {"status":"error","error":"..."}; Tempo and proxies: a text body
  defp message(body) when is_binary(body) do
    text =
      case Jason.decode(body) do
        {:ok, %{"error" => e}} when is_binary(e) -> e
        {:ok, %{"message" => e}} when is_binary(e) -> e
        _ -> body
      end

    text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 300)
  end

  defp message(_body), do: ""

  # --- arguments ---------------------------------------------------------------------------------------------------

  @doc """
  The op's arguments as one string-keyed map: `{args: [first | opts]}` puts `first` under `first_key` (when it is
  not an object), `{sql, params}` puts `sql` under `first_key` and merges `params` when it is an object.
  """
  def args(%{"args" => [first | rest]}, first_key) when not is_map(first) do
    merge(%{first_key => first}, List.first(rest))
  end

  def args(%{"args" => [opts]}, _first_key), do: merge(%{}, opts)
  def args(%{"args" => []}, _first_key), do: %{}

  def args(%{"args" => _}, _first_key),
    do: throw({:invalid, "args must be a list: [first, options]"})

  def args(%{"sql" => sql} = p, first_key) do
    params = if is_map(p["params"]), do: p["params"], else: %{}
    merge(%{first_key => sql}, params)
  end

  def args(%{} = p, _first_key), do: p

  defp merge(base, nil), do: base
  defp merge(base, %{} = opts), do: Map.merge(stringify(opts), base)
  defp merge(_base, _opts), do: throw({:invalid, "options must be an object"})

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  @doc "A required query string (PromQL, LogQL, TraceQL) of at most 16 KiB."
  def query_string(a, key \\ "query") do
    case a[key] do
      q when is_binary(q) and q != "" and byte_size(q) <= @max_query -> q
      _ -> throw({:invalid, "#{key} is required (a string of at most 16 KiB)"})
    end
  end

  @doc "An optional string argument (a label name, a scope)."
  def name_arg(a, key, required \\ false) do
    case a[key] do
      nil when not required -> nil
      v when is_binary(v) and byte_size(v) in 1..256 -> v
      _ -> throw({:invalid, "#{key} must be a string of 1..256 bytes"})
    end
  end

  @doc "An optional time argument as unix seconds (a float), `default` when absent."
  def time(a, key, default \\ nil) do
    case a[key] do
      nil -> default
      n when is_number(n) and n > 1.0e11 -> n / 1000
      n when is_number(n) and n >= 0 -> n * 1.0
      s when is_binary(s) -> iso(s, key)
      _ -> throw({:invalid, "#{key} must be unix seconds or an ISO 8601 time"})
    end
  end

  defp iso(s, key) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        DateTime.to_unix(dt, :microsecond) / 1_000_000

      _ ->
        case Float.parse(s) do
          {n, ""} -> time(%{key => n}, key)
          _ -> throw({:invalid, "#{key} must be unix seconds or an ISO 8601 time"})
        end
    end
  end

  @doc """
  `{start, end}` in unix seconds: `end` defaults to now, `start` to `end - default_span`; `start` must not be after
  `end`.
  """
  def window(a, default_span \\ 3600) do
    now = System.system_time(:millisecond) / 1000
    to = time(a, "end", now)
    from = time(a, "start", to - default_span)
    if from > to, do: throw({:invalid, "start must not be after end"})
    {from, to}
  end

  @doc "An optional integer argument in `range`, `default` when absent."
  def int(a, key, %Range{first: lo, last: hi}, default) do
    case a[key] do
      nil -> default
      n when is_integer(n) and n >= lo and n <= hi -> n
      _ -> throw({:invalid, "#{key} must be an integer in #{lo}..#{hi}"})
    end
  end

  @doc "A number for a Prometheus or Loki sample value (`NaN` and infinities as nil)."
  def num(v) when is_number(v), do: v * 1.0

  def num(v) when is_binary(v) do
    case Float.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def num(_v), do: nil

  @doc "Unix seconds as the API's query value (a decimal string, millisecond precision)."
  def secs(t), do: :erlang.float_to_binary(t * 1.0, decimals: 3)

  @doc "Runs `fun`, turning a thrown `{:invalid, message}` into `invalid_input`."
  def checked(fun) do
    fun.()
  catch
    {:invalid, m} -> {:error, Error.new(:invalid_input, m)}
  end

  @doc "The timeout of a call as seconds for the upstream's own `timeout` parameter."
  def timeout_param(opts), do: "#{max(div(opts.timeout, 1000), 1)}s"
end
