defmodule Ket.Cluster.Railway do
  @moduledoc """
  The `railway` cluster strategy (27 §12): a libcluster `Cluster.Strategy` for replicas of one Railway service.

  Every `polling_interval` (5 s, jittered by `jitter`, ±1 s) it resolves `RAILWAY_PRIVATE_DOMAIN` (AAAA and A, one
  address per replica, 27 §3.5), keeps the addresses of this node's own family (a node named `ket@10.…` talks IPv4,
  `ket@fd12:…` IPv6, see `Ket.CLI.Railway`), turns each into `<basename>@<address>` and adds the nodes with a beat
  in `ket_node_heartbeats` in the last 30 s and the same basename (#201; covers a partial DNS answer and the seconds
  after a replica starts). It connects to every node found. A node missing from both sources for `misses` polls in
  a row (3) is disconnected; Erlang distribution drops dead nodes on its own.

  Config (`config/1` builds it from `KET_*` and `RAILWAY_*`): `query` (the private domain), `node_basename`,
  `cookie` (set on this node at start: `KET_ERLANG_COOKIE`, else derived, `cookie/2`), `polling_interval`, `jitter`,
  `misses`; tests inject `resolver` (domain -> addresses), `heartbeats` (basename -> nodes) and `to_node`
  (address -> node). `snapshot/0` is the last poll for `railway_replicas.list`.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Cluster.Strategy
  alias Cluster.Strategy.State

  @interval 5_000
  @jitter 1_000
  @misses 3
  @heartbeat_window_ms 30_000

  @doc "Whether `env` runs on Railway: `RAILWAY_ENVIRONMENT_ID` and `RAILWAY_SERVICE_ID` set, `KET_RAILWAY` not `off`."
  @spec detected?(map()) :: boolean()
  def detected?(env),
    do:
      val(env["RAILWAY_ENVIRONMENT_ID"]) != nil and val(env["RAILWAY_SERVICE_ID"]) != nil and
        String.downcase(val(env["KET_RAILWAY"]) || "") != "off"

  @doc "The topology config of this node (`Ket.Cluster.topologies/2`)."
  @spec config(keyword(), map()) :: keyword()
  def config(boot, env \\ System.get_env()) do
    [
      query: val(env["RAILWAY_PRIVATE_DOMAIN"]),
      node_basename: Ket.Cluster.node_basename(),
      cookie: cookie(env, boot[:secret_key_base])
    ]
  end

  @doc """
  The distribution cookie (27 §12.3): `KET_ERLANG_COOKIE` when set; on Railway, else, derived from `secret`
  (`KET_SECRET_KEY_BASE`) and the environment and service ids (`derive_cookie/3`); nil otherwise.
  """
  @spec cookie(map(), String.t() | nil) :: String.t() | nil
  def cookie(env, secret) do
    cond do
      c = val(env["KET_ERLANG_COOKIE"]) ->
        c

      detected?(env) and is_binary(secret) and secret != "" ->
        derive_cookie(secret, val(env["RAILWAY_ENVIRONMENT_ID"]), val(env["RAILWAY_SERVICE_ID"]))

      true ->
        nil
    end
  end

  @doc """
  base32(HMAC-SHA256(secret, "ket-cluster:" <> environment_id <> ":" <> service_id)), first 32 characters: the
  replicas of one service agree, other environments and services never do.
  """
  @spec derive_cookie(String.t(), String.t(), String.t()) :: String.t()
  def derive_cookie(secret, environment_id, service_id) do
    :hmac
    |> :crypto.mac(:sha256, secret, "ket-cluster:" <> environment_id <> ":" <> service_id)
    |> Base.encode32(padding: false)
    |> binary_part(0, 32)
  end

  @doc "AAAA and A records of `domain`; [] when it does not resolve."
  @spec lookup(String.t()) :: [:inet.ip_address()]
  def lookup(domain) do
    name = String.to_charlist(domain)
    Enum.flat_map([:aaaa, :a], &:inet_res.lookup(name, :in, &1))
  end

  @doc """
  Nodes named `<basename>@…` with a beat in `ket_node_heartbeats` in the last 30 s (the heartbeat name starts with
  the Erlang node, `Ket.Boot.Heartbeat.name/0`); [] when the app DB is away.
  """
  @spec heartbeat_nodes(String.t(), integer()) :: [node()]
  # the names are the cluster's own heartbeat rows (one per live node), so the atoms are bounded
  # sobelow_skip ["DOS.StringToAtom"]
  def heartbeat_nodes(basename, now \\ System.system_time(:millisecond)) do
    since = now - @heartbeat_window_ms

    from(h in "ket_node_heartbeats", where: h.seen_at > ^since, select: h.node)
    |> Ket.Repo.all()
    |> Enum.map(&(&1 |> String.split("/") |> hd()))
    |> Enum.filter(&(String.contains?(&1, "@") and Ket.Cluster.node_basename(&1) == basename))
    |> Enum.uniq()
    |> Enum.map(&String.to_atom/1)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  The last poll of this node's strategy: `%{polled_at, peers: [%{node, address, via, first_seen_at, error}]}`
  (`via`: `dns` and/or `heartbeat`; times in ms), or nil when the strategy does not run here.
  """
  @spec snapshot() :: map() | nil
  def snapshot do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :snapshot, 2_000)
  catch
    :exit, _ -> nil
  end

  @doc false
  # bookkeeping of one poll: found nodes reset their misses (first sight kept); a known node absent from both sources
  # for `limit` polls in a row is returned as gone
  @spec track(map(), [node()], [node()], integer(), pos_integer()) :: {map(), [node()]}
  def track(known, dns, beats, now, limit) do
    found = Enum.uniq(dns ++ beats) -- [node()]

    seen =
      Map.new(found, fn n ->
        via = Enum.filter([{"dns", dns}, {"heartbeat", beats}], fn {_, l} -> n in l end)

        {n,
         %{
           first_seen: get_in(known, [n, :first_seen]) || now,
           misses: 0,
           via: Enum.map(via, &elem(&1, 0))
         }}
      end)

    {kept, gone} =
      known
      |> Map.drop(found)
      |> Enum.map(fn {n, k} -> {n, %{k | misses: k.misses + 1}} end)
      |> Enum.split_with(fn {_, k} -> k.misses < limit end)

    {Map.merge(Map.new(kept), seen), Enum.map(gone, &elem(&1, 0))}
  end

  @doc false
  # the addresses this node can reach by name: its own family when its host is an IP literal, else all
  @spec same_family([:inet.ip_address()], node()) :: [:inet.ip_address()]
  def same_family(addrs, me \\ node()) do
    case me
         |> to_string()
         |> String.split("@")
         |> List.last()
         |> to_charlist()
         |> :inet.parse_address() do
      {:ok, ip} -> Enum.filter(addrs, &(tuple_size(&1) == tuple_size(ip)))
      {:error, _} -> addrs
    end
  end

  def start_link([%State{} = state]),
    do: GenServer.start_link(__MODULE__, state, name: __MODULE__)

  @impl true
  def init(%State{config: config} = state) do
    set_cookie(config[:cookie])
    send(self(), :poll)
    {:ok, %{state | meta: %{known: %{}, errors: %{}, polled_at: nil}}}
  end

  @impl true
  def handle_info(:poll, %State{config: config} = state) do
    state = poll(state, System.system_time(:millisecond))
    interval = Keyword.get(config, :polling_interval, @interval)
    jitter = Keyword.get(config, :jitter, @jitter)

    Process.send_after(
      self(),
      :poll,
      max(interval + :rand.uniform(2 * jitter + 1) - jitter - 1, 1)
    )

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:snapshot, _from, %State{meta: meta} = state) do
    peers =
      for {n, k} <- Enum.sort(meta.known) do
        %{
          node: n,
          address: n |> to_string() |> String.split("@") |> List.last(),
          via: k.via,
          first_seen_at: k.first_seen,
          error: meta.errors[n]
        }
      end

    {:reply, %{polled_at: meta.polled_at, peers: peers}, state}
  end

  defp poll(%State{config: config, meta: meta} = state, now) do
    base = config[:node_basename] || Ket.Cluster.node_basename()
    to_node = config[:to_node] || (&default_node(base, &1))
    dns = config |> resolve() |> same_family() |> Enum.map(to_node)
    beats = (config[:heartbeats] || (&heartbeat_nodes/1)).(base)
    {known, gone} = track(meta.known, dns, beats, now, Keyword.get(config, :misses, @misses))

    _ = Strategy.disconnect_nodes(state.topology, state.disconnect, state.list_nodes, gone)

    errors =
      case Strategy.connect_nodes(
             state.topology,
             state.connect,
             state.list_nodes,
             Map.keys(known)
           ) do
        :ok -> %{}
        {:error, bad} -> Map.new(bad, fn {n, _false_or_ignored} -> {n, "unreachable"} end)
      end

    %{state | meta: %{known: known, errors: errors, polled_at: now}}
  end

  defp resolve(config) do
    case config[:query] do
      q when is_binary(q) and q != "" -> (config[:resolver] || (&lookup/1)).(q)
      _ -> []
    end
  end

  # an address of the private domain is a replica: bounded by the replica count (libcluster's DNSPoll does the same)
  # sobelow_skip ["DOS.BinToAtom"]
  defp default_node(base, ip), do: :"#{base}@#{:inet.ntoa(ip)}"

  # the cookie comes from this node's own config: one atom
  # sobelow_skip ["DOS.StringToAtom"]
  defp set_cookie(cookie),
    do: if(cookie != nil and Node.alive?(), do: Node.set_cookie(String.to_atom(cookie)))

  defp val(nil), do: nil
  defp val(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
end
