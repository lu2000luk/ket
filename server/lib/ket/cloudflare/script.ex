defmodule Ket.Cloudflare.Script do
  @moduledoc """
  The bridge handlers of `utils.cloudflare` (28 §18.1, #586): with `cloudflare: "read"` the destinations, workers and
  Logpush jobs of the invocation's env, with `cloudflare: "admin"` the export of a worker, audited as the script. They
  read `Ket.Cloudflare` directly because the Ops of a connection are org level, which a script actor never holds; the
  trusted-admin model (R-47) makes that safe, and no token or key is part of an answer. The edge log of a request is
  the Op `cloudflare_edge.http_log`. `Ket.Scripts.Bridge.Catalog` names this module at run time (the Scripts boundary
  cannot depend on this one, which fires hooks through it).

  A connection serves an env when the env is its default, a tracked worker's, or has one of its destinations.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare.{Destination, Destinations, Events, LogpushJob, Observability}
  alias Ket.Cloudflare.WorkerExports
  alias Ket.{Error, Repo}
  alias Ket.Integrations.Integration

  @hour 3_600_000

  @doc "`utils.cloudflare.destinations()`: the env's destinations and what each delivered in the last hour."
  @spec destinations(map(), map()) :: {:ok, [map()]}
  def destinations(call, _args) do
    rows = of_env(Destination, call.env_id)
    now = System.system_time(:millisecond)

    counts =
      with [_ | _] <- rows, {:ok, counts} <- Events.delivered(call.env_id, {now - @hour, now}) do
        counts
      else
        _ -> %{}
      end

    {:ok,
     for d <- rows do
       %{
         "id" => d.id,
         "name" => d.name,
         "signals" => [to_string(d.signal)],
         "envId" => d.env_id,
         "cloudflareName" => d.cloudflare_ref,
         "mode" => to_string(d.mode),
         "lastDeliveryAt" => ms(d.last_delivery_at),
         "itemsLastHour" => counts[d.id] || 0
       }
     end}
  end

  @doc "`utils.cloudflare.logpushJobs()`: the env's Logpush jobs with Cloudflare's last word on each."
  @spec logpush_jobs(map(), map()) :: {:ok, [map()]}
  def logpush_jobs(call, _args) do
    {:ok,
     for j <- of_env(LogpushJob, call.env_id) do
       %{
         "id" => j.id,
         "dataset" => j.dataset,
         "enabled" => j.enabled,
         "lastComplete" => ms(j.cloudflare_last_complete || j.last_delivery_at),
         "lastError" => j.cloudflare_error || j.last_error
       }
     end}
  end

  defp of_env(schema, env_id),
    do: Repo.all(from(r in schema, where: r.env_id == ^env_id, order_by: [r.inserted_at, r.id]))

  @doc "`utils.cloudflare.workers()`: the workers of the env's connections, read from Cloudflare now."
  @spec workers(map(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def workers(call, _args) do
    call
    |> installs()
    |> Enum.reduce_while({:ok, []}, fn i, {:ok, acc} ->
      case WorkerExports.all(i) do
        {:ok, rows} -> {:cont, {:ok, acc ++ Enum.map(rows, &worker(&1, i, call.env_id))}}
        error -> {:halt, error}
      end
    end)
  end

  defp worker(w, i, env_id) do
    names = for {signal, ns} <- names(i, env_id, w.account_id), n <- ns, do: {signal, n}
    sends? = fn signal, s -> s.enabled and Enum.any?(s.destinations, &({signal, &1} in names)) end

    %{
      "name" => w.script,
      "accountId" => w.account_id,
      "traces" => sends?.("traces", w.traces),
      "logs" => sends?.("logs", w.logs),
      "destinations" => Enum.uniq(w.traces.destinations ++ w.logs.destinations),
      "headSamplingRate" => w.traces.head_sampling_rate || w.logs.head_sampling_rate,
      "tracked" => "#{w.account_id}/#{w.script}" in (i.config["workers"] || []),
      "lastDeployAt" => iso_ms(w.deployed_at)
    }
  end

  @doc """
  `utils.cloudflare.setWorkerExport(worker, {traces, logs})`: true sends that signal of the worker to the env's
  destinations, false takes them out again, absent leaves it.
  """
  @spec set_worker_export(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def set_worker_export(call, args) do
    wanted = for s <- Observability.signals(), is_boolean(args[s]), do: {s, args[s]}

    with {:ok, script} <- script(args["worker"]),
         :ok <- something(wanted),
         {:ok, install, w} <- find(call, script),
         names = names(install, call.env_id, w.account_id),
         :ok <- reachable(wanted, names) do
      {on, off} = Enum.split_with(wanted, &elem(&1, 1))
      base = %{scripts: [script], account_id: w.account_id}

      disable = &WorkerExports.disable(install, Map.put(base, :names, Map.take(names, &1)))

      # each is audited before the next, which may fail
      with {:ok, a} <- turn(on, &enable(install, base, call.env_id, &1)),
           audit(call, install, script, {"enable", on}, a),
           {:ok, b} <- turn(off, disable) do
        audit(call, install, script, {"disable", off}, b)
        results = a ++ b

        {:ok,
         %{
           "ok" => Enum.all?(results, & &1.ok),
           "wranglerDiff" => Enum.map_join(results, "", & &1.diff_toml)
         }}
      end
    end
  end

  defp turn([], _fun), do: {:ok, []}
  defp turn(wanted, fun), do: wanted |> Enum.map(&elem(&1, 0)) |> fun.()

  defp enable(install, base, env_id, signals) do
    ids =
      for d <- own(install, env_id, base.account_id), to_string(d.signal) in signals, do: d.id

    WorkerExports.enable(install, Map.put(base, :destinations, ids))
  end

  defp script(name) when is_binary(name) and byte_size(name) in 1..255, do: {:ok, name}
  defp script(_), do: invalid("worker is the Worker's name at Cloudflare")

  defp something([]), do: invalid("say what to change: {traces: true} or {logs: false}")
  defp something(_), do: :ok

  defp reachable(wanted, names) do
    case for {signal, true} <- wanted, names[signal] in [nil, []], do: signal do
      [] ->
        :ok

      missing ->
        invalid(
          "This environment has no #{Enum.join(missing, " and ")} destination of the Worker's connection to send to. " <>
            "Create one with cloudflare_destinations.create and integration."
        )
    end
  end

  # the connection whose account has the worker
  defp find(call, script) do
    found = for i <- installs(call), r = worker_of(i, script), do: r

    case Enum.find(found, List.first(found), &match?({:ok, _, _}, &1)) do
      nil ->
        {:error,
         Error.new(
           :not_found,
           "No Cloudflare connection of this environment has a Worker named #{script}. " <>
             "utils.cloudflare.workers() lists them; names are case sensitive."
         )}

      found ->
        found
    end
  end

  # nil when the connection does not have it
  defp worker_of(install, script) do
    with {:ok, rows} <- WorkerExports.all(install) do
      w = Enum.find(rows, &(&1.script == script and &1.state != "gone"))
      if w, do: {:ok, install, w}
    end
  end

  defp installs(call) do
    from(i in Integration,
      where: i.org_id == ^call.org_id and i.kind == "cloudflare" and i.enabled,
      where: is_nil(i.deleted_at),
      order_by: [i.inserted_at, i.id]
    )
    |> Repo.all()
    |> Enum.filter(fn i ->
      call.env_id in [i.config["env_id"], i.env_id | Map.values(i.config["worker_envs"] || %{})] or
        Enum.any?(Destinations.of_install(i.id), &(&1.env_id == call.env_id))
    end)
  end

  # what Ket has at Cloudflare for the env in that account
  defp own(install, env_id, account) do
    for d <- Destinations.of_install(install.id),
        d.env_id == env_id and d.account_id == account and d.mode == :api and
          d.cloudflare_ref != nil,
        do: d
  end

  defp names(install, env_id, account),
    do: install |> own(env_id, account) |> Enum.group_by(&to_string(&1.signal), & &1.name)

  defp audit(call, install, script, {op, wanted}, results) do
    for r <- results, r.ok and r.changed do
      Ket.Audit.record(%{
        org_id: call.org_id,
        actor_kind: "script",
        actor_id: to_string(call[:scv_id]),
        op: "cloudflare_workers." <> op,
        resource_type: "integration",
        resource_id: install.id,
        changes: %{
          worker: [nil, script],
          export: [nil, Map.new(wanted)],
          cloudflare_request_id: [nil, r.request_id]
        }
      })
    end
  end

  defp ms(nil), do: nil
  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)

  defp iso_ms(s) do
    case DateTime.from_iso8601(s || "") do
      {:ok, t, _} -> DateTime.to_unix(t, :millisecond)
      _ -> nil
    end
  end

  defp invalid(message), do: {:error, Error.new(:invalid_input, message)}
end
