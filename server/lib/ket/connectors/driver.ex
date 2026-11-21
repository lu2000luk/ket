defmodule Ket.Connectors.Driver do
  @moduledoc """
  What a connector kind implements (03 §12.2). `cfg` is the resolved target: `%{ip, host, port, settings,
  credentials, tls, mode, pool_size, statement_timeout_ms}` (`ip` already passed the egress guard and is the address
  to connect to; `host` drives SNI and certificate checks).

    * `validate/2` checks settings and credentials when they are stored (`{:error, message}`)
    * `start/1` starts the pool's connections, linked to the caller (`Ket.Connectors.Pool`); it must not block on
      the network
    * `query/4` runs one `kind_op` with `opts` `access` (`:read | :write`), `timeout` (ms), `max_rows`,
      `statement_timeout_ms`; `{:error, {:connect, message}}` is a connect failure (counted by the circuit breaker)
    * `ping/2` connects once without a pool (`connectors.test`) and returns `:ok` or `{:error, message}`
  """
  alias Ket.Error

  @callback validate(map(), map()) :: :ok | {:error, String.t()}
  @callback start(map()) :: {:ok, term()} | {:error, term()}
  @callback stop(term()) :: :ok
  @callback query(term(), String.t(), map(), map()) ::
              {:ok, term()} | {:error, Error.t() | {:connect, String.t()}}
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
  and `disable` for the others.
  """
  def tls(%{tls: tls, host: host, ip: ip}) do
    case Map.get(tls || %{}, "mode") || default_mode(ip) do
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
