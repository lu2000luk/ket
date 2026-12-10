defmodule Ket.Railway.Diagnose do
  @moduledoc """
  The cluster troubleshooter (`railway_cluster.diagnose`, 27 §16 idea 13, #574): the checks of `ket doctor`
  (`Ket.Cluster.Doctor.railway/3`, run on this node with its own cookie), the strategy's last DNS answer and
  connection errors (`Ket.Cluster.Railway.snapshot/0`), and, through the instance connection, Ket's replicas
  with their Railway status and cluster state (`Ket.Railway.Scale.view/3`). For each replica that is running
  but not clustered (or the one asked for, at most 5) it reads Railway's `dnsQueryLogs` and `networkFlowLogs`
  of that replica (the newest 50 of each) when the token can read them **[verify the filter semantics]**.
  """
  alias Ket.Cluster.Doctor
  alias Ket.Cluster.Railway, as: Strategy
  alias Ket.Error
  alias Ket.Railway, as: R
  alias Ket.Railway.{Client, Scale}

  @max_replicas 5
  @logs 50

  @doc "The diagnosis. `opts`: `replica_id`, `doctor` (options of `Ket.Cluster.Doctor.railway/3`), `nodes`."
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    boot = Application.get_env(:ket, :boot, [])
    snap = Strategy.snapshot() || %{polled_at: nil, peers: []}
    {connected, view, api_error} = replicas(opts)

    %{
      checks: checks(boot, view, opts),
      strategy: to_string(boot[:cluster_strategy] || :none),
      strategy_note: boot[:cluster_strategy_note],
      polled_at: snap.polled_at,
      peers:
        for p <- snap.peers do
          %{node: to_string(p.node), address: p.address, via: p.via, error: p.error}
        end,
      connected: connected,
      api_error: api_error,
      replicas: if(view, do: diagnose(view, opts[:replica_id]), else: [])
    }
  end

  # ket doctor's Railway checks with this node's cookie and the running replicas
  defp checks(boot, view, opts) do
    doctor =
      Keyword.merge(
        [
          node_cookie: if(Node.alive?(), do: Atom.to_string(Node.get_cookie())),
          replicas: if(view, do: view.running |> Map.values() |> Enum.sum())
        ],
        opts[:doctor] || []
      )

    for {name, status, detail} <- Doctor.railway(System.get_env(), boot, doctor),
        do: %{check: name, status: Atom.to_string(status), detail: detail}
  end

  defp replicas(opts) do
    case R.own_service() do
      {:ok, t} ->
        case Scale.read(t) do
          {:ok, st} -> {true, Map.put(Scale.view(t, st, opts[:nodes]), :target, t), nil}
          {:error, %Error{} = e} -> {true, nil, e.message}
        end

      {:error, %Error{} = e} ->
        {false, nil, e.message}
    end
  end

  defp diagnose(view, wanted) do
    t = view.target

    picked =
      view.replicas
      |> Enum.filter(fn r ->
        if wanted, do: r.id == wanted, else: r.status == "RUNNING" and r.clustered == false
      end)
      |> Enum.take(@max_replicas)
      |> MapSet.new(& &1.id)

    for r <- view.replicas do
      base = Map.take(r, [:id, :region, :status, :node, :clustered])

      if MapSet.member?(picked, r.id),
        do: Map.merge(base, logs(t, r.id)),
        else: Map.merge(base, %{dns_logs: nil, flow_logs: nil, logs_error: nil})
    end
  end

  defp logs(t, replica) do
    vars = %{
      "environmentId" => t.environment_id,
      "serviceId" => t.service_id,
      "deploymentInstanceId" => replica,
      "beforeLimit" => @logs
    }

    {dns, e1} = read(t, :dns_query_logs, "dnsQueryLogs", vars)
    {flows, e2} = read(t, :network_flow_logs, "networkFlowLogs", vars)

    %{
      dns_logs: dns && Enum.map(dns, &dns_row/1),
      flow_logs: flows && Enum.map(flows, &flow_row/1),
      logs_error: e1 || e2
    }
  end

  defp read(t, query, field, vars) do
    case Client.run(t.conn, query, vars) do
      {:ok, %{^field => rows}, _} when is_list(rows) ->
        {rows, nil}

      {:ok, _, _} ->
        {[], nil}

      {:error, %Error{details: %{reason: "not_authorized"}}} ->
        {nil, "the token cannot read #{field}"}

      {:error, %Error{} = e} ->
        {nil, e.message}
    end
  end

  defp dns_row(r),
    do: %{
      at: r["queriedAt"],
      name: r["qname"],
      type: r["qtype"],
      zone: r["queryZone"],
      rcode: r["rcode"],
      answers: r["answers"] || []
    }

  defp flow_row(r),
    do: %{
      at: r["captureStart"],
      direction: r["direction"],
      src: "#{r["srcAddr"]}:#{r["srcPort"]}",
      dst: "#{r["dstAddr"]}:#{r["dstPort"]}",
      protocol: r["l4Protocol"],
      state: r["flowState"],
      drop_cause: r["dropCause"],
      peer: r["peerKind"],
      packets: r["packetCount"],
      bytes: r["byteCount"],
      latency_ms: r["l4LatencyMs"]
    }
end
