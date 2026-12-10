defmodule Ket.Cluster.Doctor do
  @moduledoc """
  The Railway cluster checks (27 §16 idea 13, #574), shared by `ket doctor` and `railway_cluster.diagnose`:
  detection, the cluster strategy, the private DNS answer of `RAILWAY_PRIVATE_DOMAIN`, every other replica's
  address reachable on the distribution port (`KET_DIST_PORT`, default 9100) and epmd (4369), cookie agreement
  (the cookie this node uses against the one its replicas derive) and single-node backends with replicas.

  Each check is `{name, :ok | :warn | :error | :info, detail}`. Off Railway the list is one `info` line. Options
  (tests and the running node): `resolve` (domain → addresses), `connect` (`(address, port) -> :ok | {:error,
  reason}`), `own_addrs` (this container's addresses), `node_cookie` (the running node's cookie; default
  `RELEASE_COOKIE`, which `ket-entry` exports), `replicas` (running replicas, when known).
  """
  alias Ket.Cluster.Railway

  @epmd 4369
  @dist 9100
  @connect_ms 1_000

  @type check :: {String.t(), :ok | :warn | :error | :info, String.t()}

  @doc "The checks for `env` (the OS environment) and `boot` (the parsed config)."
  @spec railway(map(), keyword(), keyword()) :: [check()]
  def railway(env, boot, opts \\ []) do
    if Railway.detected?(env) do
      domain = val(env["RAILWAY_PRIVATE_DOMAIN"])
      addrs = if domain, do: Keyword.get(opts, :resolve, &Railway.lookup/1).(domain), else: []
      own = Keyword.get_lazy(opts, :own_addrs, &local_addrs/0)

      [
        detection(env),
        strategy(boot),
        dns(domain, addrs),
        peers(addrs -- own, port(env), Keyword.get(opts, :connect, &tcp/2)),
        cookie(env, boot, opts),
        backends(boot, opts[:replicas])
      ]
    else
      [{"railway", :info, "not on Railway"}]
    end
  end

  defp detection(env) do
    service = val(env["RAILWAY_SERVICE_NAME"]) || val(env["RAILWAY_SERVICE_ID"])
    where = val(env["RAILWAY_ENVIRONMENT_NAME"]) || val(env["RAILWAY_ENVIRONMENT_ID"])
    replica = val(env["RAILWAY_REPLICA_ID"])
    region = val(env["RAILWAY_REPLICA_REGION"])

    {"railway", :ok,
     "service #{service} in #{where}" <>
       if(replica, do: ", replica #{replica}", else: "") <>
       if(region, do: " in #{region}", else: "")}
  end

  defp strategy(boot) do
    case {boot[:cluster_strategy], boot[:cluster_strategy_note]} do
      {:railway, _} ->
        {"cluster strategy", :ok, "railway"}

      {_, note} when is_binary(note) ->
        {"cluster strategy", :warn, note}

      {other, _} ->
        {"cluster strategy", :info, "#{other || :none}: replicas do not cluster on their own"}
    end
  end

  defp dns(nil, _addrs),
    do:
      {"private DNS", :error,
       "RAILWAY_PRIVATE_DOMAIN is unset: turn on private networking for the service"}

  defp dns(domain, []),
    do:
      {"private DNS", :error,
       "#{domain} does not resolve: private networking answers at runtime only"}

  defp dns(domain, addrs),
    do: {"private DNS", :ok, "#{domain}: #{Enum.map_join(addrs, ", ", &ntoa/1)}"}

  defp peers([], _port, _connect),
    do: {"replica ports", :info, "no other replica in the DNS answer"}

  defp peers(addrs, port, connect) do
    bad =
      for a <- addrs, p <- [port, @epmd], r <- [connect.(a, p)], r != :ok do
        "#{ntoa(a)}:#{p} #{reason(r)}"
      end

    if bad == [],
      do: {"replica ports", :ok, "#{length(addrs)} replicas answer on #{port} and #{@epmd}"},
      else: {"replica ports", :error, "unreachable: " <> Enum.join(bad, ", ")}
  end

  defp reason({:error, r}) when is_atom(r), do: Atom.to_string(r)
  defp reason(_r), do: "failed"

  defp cookie(env, boot, opts) do
    expected = Railway.cookie(env, boot[:secret_key_base])
    actual = opts[:node_cookie] || val(env["RELEASE_COOKIE"])

    source =
      if val(env["KET_ERLANG_COOKIE"]),
        do: "KET_ERLANG_COOKIE",
        else: "derived from KET_SECRET_KEY_BASE"

    cond do
      expected == nil ->
        {"cluster cookie", :error, "no cookie: set KET_SECRET_KEY_BASE (or KET_ERLANG_COOKIE)"}

      actual != nil and actual != expected ->
        {"cluster cookie", :error,
         "this node's cookie differs from the one its replicas use (#{source}): start it through ket-entry"}

      true ->
        {"cluster cookie", :ok, source}
    end
  end

  defp backends(boot, replicas) do
    single =
      [
        String.starts_with?(boot[:app_db_url] || "", "file:") && "a local SQLite app DB",
        boot[:analytics_db] == :duckdb && "DuckDB"
      ]
      |> Enum.filter(&is_binary/1)

    cond do
      single == [] ->
        {"single-node backends", :ok, "none"}

      is_integer(replicas) and replicas > 1 ->
        {"single-node backends", :error,
         "#{replicas} replicas run with #{Enum.join(single, " and ")}: scale to one replica or move to Postgres and ClickHouse"}

      true ->
        {"single-node backends", :warn,
         "#{Enum.join(single, " and ")}: this service must keep one replica"}
    end
  end

  defp port(env) do
    case Integer.parse(val(env["KET_DIST_PORT"]) || "") do
      {p, ""} when p in 1..65_535 -> p
      _ -> @dist
    end
  end

  defp tcp(addr, port) do
    case :gen_tcp.connect(addr, port, [:binary, active: false], @connect_ms) do
      {:ok, s} ->
        :gen_tcp.close(s)
        :ok

      {:error, _} = e ->
        e
    end
  end

  defp local_addrs do
    case :inet.getifaddrs() do
      {:ok, ifs} -> for {_name, flags} <- ifs, {:addr, ip} <- flags, do: ip
      _ -> []
    end
  end

  defp ntoa(ip), do: ip |> :inet.ntoa() |> to_string()

  defp val(nil), do: nil
  defp val(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
end
