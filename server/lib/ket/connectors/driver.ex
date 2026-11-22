defmodule Ket.Connectors.Driver do
  @moduledoc """
  What a connector kind implements (03 §12.2). `cfg` is the resolved target: `%{ip, host, port, settings,
  credentials, tls, mode, pool_size, statement_timeout_ms}` (`ip` already passed the egress guard and is the address
  to connect to; `host` drives SNI and certificate checks).

    * `validate/2` checks settings and credentials when they are stored (`{:error, message}`)
    * `start/1` starts the pool's connections, linked to the caller (`Ket.Connectors.Pool`); it must not block on
      the network
    * `query/4` runs one `kind_op` with `opts` `access` (`:read | :write`), `timeout` (ms), `max_rows`,
      `statement_timeout_ms`; `{:error, {:connect, message}}` is a connect failure (counted by the circuit breaker),
      `{:error, {:busy, error}}` a pool queue drop or client timeout (`error` when the pool succeeded recently, else
      a connect failure)
    * `ping/2` connects once without a pool (`connectors.test`) and returns `:ok` or `{:error, message}`
    * `host/1` the host name the egress guard resolves (`nil`: no network, a local SQLite file)

  `cfg.ip` is nil when `host/1` is nil.
  """
  alias Ket.Error

  @callback host(map()) :: String.t() | nil
  @callback validate(map(), map()) :: :ok | {:error, String.t()}
  @callback start(map()) :: {:ok, term()} | {:error, term()}
  @callback stop(term()) :: :ok
  @callback query(term(), String.t(), map(), map()) ::
              {:ok, term()} | {:error, Error.t() | {:connect, String.t()} | {:busy, Error.t()}}
  @callback ping(map(), timeout()) :: :ok | {:error, String.t()}

  @max_bytes 4 * 1024 * 1024

  @doc "The response cap of one query (4 MiB of JSON)."
  def max_bytes, do: @max_bytes

  @doc """
  `term` as JSON-safe data: binaries that are not valid UTF-8 become `%{"$base64" => ...}`, `Decimal` a string,
  dates and times ISO 8601, tuples lists, other structs their `to_string/1` (or `inspect/1`).
  """
  def json(nil), do: nil
  def json(b) when is_boolean(b), do: b
  def json(n) when is_number(n), do: n
  def json(a) when is_atom(a), do: Atom.to_string(a)

  def json(b) when is_binary(b),
    do: if(String.valid?(b), do: b, else: %{"$base64" => Base.encode64(b)})

  def json(l) when is_list(l), do: Enum.map(l, &json/1)
  def json(t) when is_tuple(t), do: t |> Tuple.to_list() |> json()
  def json(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  def json(%DateTime{} = d), do: DateTime.to_iso8601(d)
  def json(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d)
  def json(%Date{} = d), do: Date.to_iso8601(d)
  def json(%Time{} = d), do: Time.to_iso8601(d)

  def json(%{__struct__: _} = s) do
    to_string(s)
  rescue
    Protocol.UndefinedError -> inspect(s)
  end

  def json(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), json(v)} end)
  def json(other), do: inspect(other)

  @doc "Encoded size of `term` in bytes."
  def size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()

  @doc """
  TLS options for `cfg` or `false`: mode `disable`, `require` (encrypted, unverified) or `verify_full` (chain and
  host name; the optional `ca_pem` replaces the system CA store). The default is `verify_full` for public addresses
  or when `ca_pem` is set, and `disable` for the others.
  """
  def tls(%{tls: tls, host: host, ip: ip}) do
    tls = tls || %{}

    case tls["mode"] || (tls["ca_pem"] && "verify_full") || default_mode(ip) do
      "disable" ->
        false

      "require" ->
        [verify: :verify_none]

      "verify_full" ->
        [
          verify: :verify_peer,
          depth: 4,
          cacerts: cacerts(tls["ca_pem"]),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ sni(host)
    end
  end

  # any non-public address (private, or loopback exempted by allow_hosts) defaults to plain TCP
  defp default_mode(ip), do: if(Ket.Egress.blocked(ip, false), do: "disable", else: "verify_full")

  # shortcut: an IP-literal host is verified by chain only (no SNI, no host name check); add IP SAN checks if needed
  defp sni(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _} -> [server_name_indication: :disable]
      _ -> [server_name_indication: String.to_charlist(host)]
    end
  end

  defp cacerts(nil), do: :public_key.cacerts_get()

  defp cacerts(pem),
    do: for({:Certificate, der, _} <- :public_key.pem_decode(pem), do: der)

  @doc "Validates the shared `tls` setting."
  def validate_tls(nil), do: :ok

  def validate_tls(%{} = tls) do
    cond do
      Map.get(tls, "mode") not in [nil, "disable", "require", "verify_full"] ->
        {:error, "tls.mode must be disable, require or verify_full"}

      is_binary(tls["ca_pem"]) and
          not Enum.any?(:public_key.pem_decode(tls["ca_pem"]), &match?({:Certificate, _, _}, &1)) ->
        {:error, "tls.ca_pem holds no PEM certificate"}

      true ->
        :ok
    end
  end

  def validate_tls(_), do: {:error, "tls must be an object"}

  @doc "Validates `host` and `port` settings."
  def validate_target(settings, default_port) do
    host = settings["host"]
    port = Map.get(settings, "port", default_port)

    cond do
      not (is_binary(host) and host =~ ~r/\A[A-Za-z0-9.\-:\[\]]{1,253}\z/) ->
        {:error, "settings.host must be a host name or IP address"}

      not (is_integer(port) and port in 1..65_535) ->
        {:error, "settings.port must be 1..65535"}

      true ->
        validate_tls(settings["tls"])
    end
  end

  # --- shared by the SQL kinds (mysql, sqlite, clickhouse) ----------------------------------------------------------

  @max_sql 1_048_576
  @max_params 1000

  @doc """
  `{sql, params}` of a `sql.query` payload (`kind_op` `sql.query` or `query`): sql at most 1 MiB, params a list of
  at most 1000 (or, with `named: true`, also an object of at most 1000).
  """
  def sql_input(op, payload, opts \\ [])

  def sql_input(op, %{"sql" => sql} = p, opts)
      when op in ["sql.query", "query"] and is_binary(sql) and byte_size(sql) <= @max_sql do
    case Map.get(p, "params") || [] do
      l when is_list(l) and length(l) <= @max_params ->
        {:ok, sql, l}

      %{} = m when map_size(m) <= @max_params ->
        if opts[:named], do: {:ok, sql, m}, else: params_error(opts)

      _ ->
        params_error(opts)
    end
  end

  def sql_input(op, _payload, _opts) when op in ["sql.query", "query"],
    do: {:error, Error.new(:invalid_input, "sql.query needs sql (a string of at most 1 MiB)")}

  def sql_input(op, _payload, opts),
    do:
      {:error,
       Error.new(:invalid_input, "#{opts[:kind] || "sql"} connectors run sql.query, not #{op}")}

  defp params_error(opts) do
    what = if opts[:named], do: "a list or an object", else: "a list"
    {:error, Error.new(:invalid_input, "params must be #{what} of at most #{@max_params}")}
  end

  @quoted ~r/'(?:[^']|'')*'|"(?:[^"]|"")*"|`[^`]*`/
  @read_prefixes ~w(select with explain show describe desc values table pragma)

  @doc """
  Best-effort read check for kinds without a read-only session (Turso over HTTP): the statement, after comments
  and `(`, starts with one of `prefixes` (default SELECT WITH EXPLAIN SHOW DESCRIBE VALUES TABLE), holds no
  second statement, and a WITH has no INSERT, REPLACE, UPDATE or DELETE after its CTE list.
  """
  def read_statement?(sql, prefixes \\ @read_prefixes -- ["pragma"]) do
    s = sql |> strip_comments() |> String.trim_leading("(") |> String.trim_leading()
    word = s |> String.split(~r/[^A-Za-z]/, parts: 2) |> hd() |> String.downcase()
    word in prefixes and not multi_statement?(s) and not (word == "with" and writable_cte?(s))
  end

  # `WITH x AS (...) DELETE ...`: DML keywords outside quotes and parentheses
  defp writable_cte?(sql) do
    sql
    |> String.replace(@quoted, "")
    |> strip_parens()
    |> String.match?(~r/\b(insert|replace)\s+(or\s+\w+\s+)?into\b|\bupdate\b|\bdelete\s+from\b/i)
  end

  defp strip_parens(s) do
    case String.replace(s, ~r/\([^()]*\)/, " ") do
      ^s -> s
      next -> strip_parens(next)
    end
  end

  defp strip_comments(sql) do
    trimmed = String.trim_leading(sql)

    cond do
      String.starts_with?(trimmed, "--") ->
        trimmed |> String.split("\n", parts: 2) |> Enum.at(1, "") |> strip_comments()

      String.starts_with?(trimmed, "/*") ->
        trimmed |> String.split("*/", parts: 2) |> Enum.at(1, "") |> strip_comments()

      true ->
        trimmed
    end
  end

  # a `;` outside quotes followed by more than whitespace
  defp multi_statement?(sql) do
    sql
    |> String.replace(@quoted, "")
    |> String.split(";", parts: 2)
    |> case do
      [_one] -> false
      [_first, rest] -> String.trim(rest) != ""
    end
  end

  @doc """
  Row lists as `{objects, truncated}`: each row an object keyed by `columns` with `Driver.json/1` values, cut at
  `max_rows` or 4 MiB of JSON.
  """
  def take_rows(rows, columns, max_rows, decode \\ &json/1),
    do: take_rows(rows, columns, max_rows, decode, {[], 0, 0})

  defp take_rows([], _cols, _max, _decode, {acc, _n, _bytes}), do: {Enum.reverse(acc), false}

  defp take_rows(_rows, _cols, max, _decode, {acc, n, _bytes}) when n >= max,
    do: {Enum.reverse(acc), true}

  defp take_rows([row | rest], cols, max, decode, {acc, n, bytes}) do
    obj = cols |> Enum.zip(Enum.map(row, decode)) |> Map.new()
    bytes = bytes + size(obj)

    if bytes > @max_bytes,
      do: {Enum.reverse(acc), true},
      else: take_rows(rest, cols, max, decode, {[obj | acc], n + 1, bytes})
  end

  # --- shared by the HTTP-based kinds (sqlite over HTTP, http) -------------------------------------------------------

  @doc """
  `Ket.Egress.request/5` options for a request to `url` of `cfg`: the config's `private_network`, the connectors'
  `allow_hosts`, and TLS options (`require`, `ca_pem`) when `tls` is set and `url` is https.
  """
  def egress_opts(cfg, url, timeout, max_body) do
    tls =
      if cfg.settings["tls"] && URI.parse(url).scheme == "https",
        do: tls(cfg),
        else: false

    [
      timeout: timeout,
      max_body: max_body,
      allow_private: cfg.private_network,
      allow_hosts: cfg.allow_hosts
    ] ++ if(tls, do: [transport_opts: tls], else: [])
  end

  @doc "A `Ket.Egress` error as a connector error (`{:connect, message}` for transport failures)."
  def egress_error({:blocked, r}),
    do: Error.new(:forbidden, "egress blocked: a #{r} address", %{reason: "egress_blocked"})

  def egress_error(:nxdomain),
    do: Error.new(:connector_error, "the host does not resolve", %{reason: "nxdomain"})

  def egress_error(:timeout), do: Error.new(:deadline_exceeded, "the request timed out")
  def egress_error(:invalid_url), do: Error.new(:invalid_input, "invalid URL")
  def egress_error(reason), do: {:connect, reason(reason)}

  @doc "A connect-failure message without credentials."
  # Redix wraps a server error (WRONGPASS) in a connection error whose message is inspect/1 of it
  def reason(%{__exception__: true, reason: %{__exception__: true} = inner}), do: reason(inner)
  def reason(e) when is_exception(e), do: Exception.message(e)
  def reason(%{message: m}) when is_binary(m), do: m
  def reason(%{reason: r}), do: reason(r)
  def reason(r) when is_atom(r), do: Atom.to_string(r)
  def reason({:tls_alert, {_, m}}), do: "tls: #{m}"
  def reason(r), do: inspect(r, limit: 5, printable_limit: 200)
end
