defmodule Ket.Railway.Monitors do
  @moduledoc """
  Railway services and replicas as KRM monitors (27 §6.2), `platform = 'railway'`, `group_key =
  'railway:<service id>'`; they have no agent, token or config editor of their own.

  - **Service monitor**, one per tracked service, permanent: `rw.<service-slug>` (deduplicated with a numeric
    suffix), holding the service series (replica sums, volumes, HTTP metrics). Its state: `online` while a replica
    runs, else `pending`, `degraded` or `offline` from its replicas; `retired` when untracked.
  - **Replica monitors**, one per replica (`deploymentInstanceId`), created on first sight: `rw.<slug>.<first 8
    of the replica id>`. State from Railway: `RUNNING` → online; `INITIALIZING`, `RESTARTING`, `CREATED` → pending;
    `CRASHED`, `UNRESPONSIVE` → degraded; `EXITED`, `STOPPED`, `SKIPPED` → offline; `REMOVING`, `REMOVED` or absent
    from the latest deployment for 10 minutes → `retired`. A monitor with an agent keeps the agent's state while
    present (26 §9.1) and shows the Railway status in `platform_ref`.
  - **Ket's own replicas** (`adopt/4`): the replica monitor of a Ket node is its self-monitor `ket@<hostname>`
    (26 §10), matched by `RAILWAY_REPLICA_ID` or, failing that, by region (and deployment) and the first sight
    closest to the node's start. A `ket@<hostname>` monitor that already exists (KRM enabled on the node) takes
    the Railway fields and the replica monitor is deleted; else the replica monitor is renamed. The adopted monitor
    keeps the node's Erlang name and roles in `platform_ref` (`node`, `roles`). `cluster_nodes/0` lists every Ket
    node of the cluster from the node info `:pg` group (`Ket.Cluster.NodeInfo`, 27 §15), so the poller on any
    node adopts every replica without an API call; `own_replicas/1` gives Ket's replica monitors to
    `railway_replicas.list`.
  - **Churn**: retired monitors do not count toward `max_monitors` and are deleted after `railway.retired_keep`
    days (default 30, `delete_retired/2`); their series stay until their own retention.
  """
  import Ecto.Query

  require Logger

  alias Ket.Cluster.NodeInfo
  alias Ket.Krm
  alias Ket.Krm.Monitor
  alias Ket.Railway.Env
  alias Ket.Railway.Hooks
  alias Ket.Repo

  @absent_ms 10 * 60_000
  @author "railway"
  @states %{
    "RUNNING" => "online",
    "INITIALIZING" => "pending",
    "RESTARTING" => "pending",
    "CREATED" => "pending",
    "CRASHED" => "degraded",
    "UNRESPONSIVE" => "degraded",
    "EXITED" => "offline",
    "STOPPED" => "offline",
    "SKIPPED" => "offline",
    "REMOVING" => "retired",
    "REMOVED" => "retired"
  }

  @doc "The KRM state of a Railway instance status (27 §6.2); unknown statuses are `pending`."
  @spec state_of(String.t() | nil) :: String.t()
  def state_of(status), do: Map.get(@states, status, "pending")

  @doc "The group key of a Railway service."
  @spec group_key(String.t()) :: String.t()
  def group_key(service_id), do: "railway:" <> service_id

  @doc "The monitor target of a Ket env (`Ket.Krm.create_monitor/3`), or nil for an unknown env."
  @spec target(String.t()) :: map() | nil
  def target(env_id) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         %{} = prj <- Ket.Tenancy.get_project(env.project_id) do
      %{org_id: prj.org_id, project_id: prj.id, env_id: env.id, env: env}
    else
      _ -> nil
    end
  end

  @doc "The monitors of a service group in an env (service first, then replicas by name)."
  @spec group(String.t(), String.t()) :: [Monitor.t()]
  def group(env_id, service_id) do
    gk = group_key(service_id)

    from(m in Monitor, where: m.env_id == ^env_id and m.group_key == ^gk)
    |> Repo.all()
    |> Enum.sort_by(&{kind(&1) != "service", &1.name})
  end

  @doc "`service` or `replica`."
  @spec kind(Monitor.t()) :: String.t() | nil
  def kind(%Monitor{platform_ref: ref}), do: (ref || %{})["kind"]

  @doc """
  The service monitor of `svc` (`%{id, name, project_id, environment_id, region, project, environment}`) in
  `target`'s env, created on first call; its names follow Railway's. `{:ok, monitor}` or `{:error, e}`.
  """
  @spec service_monitor(map(), map()) :: {:ok, Monitor.t()} | {:error, term()}
  def service_monitor(target, svc) do
    ref =
      %{
        "kind" => "service",
        "service_id" => svc.id,
        "service" => svc[:name],
        "project_id" => svc[:project_id],
        "project" => svc[:project],
        "environment_id" => svc[:environment_id],
        "environment" => svc[:environment],
        "region" => svc[:region],
        "own" => svc[:own] == true,
        "deployment_id" => svc[:deployment_id],
        "deployment_status" => svc[:deployment_status]
      }
      |> drop_nil()

    case Enum.find(group(target.env_id, svc.id), &(kind(&1) == "service")) do
      nil ->
        create(target, svc, "rw." <> slug(svc[:name] || svc.id), ref)

      m ->
        {:ok, put_ref(m, Map.merge(m.platform_ref, ref))}
    end
  end

  @doc """
  Brings the replica monitors of `svc` in line with Railway's `instances` (`[%{"id", "region", "status"}]` of the
  latest deployment, `deployment_id` its id) at `now` (ms): creates new ones, updates status and state, retires
  the gone ones. Returns `%{replica_id => monitor}` of the live replicas. A replica that appears, changes status
  or retires fires `railway.replicasChanged` (`Ket.Railway.Hooks`).
  """
  @spec sync_replicas(map(), map(), [map()], String.t() | nil, integer()) :: %{
          String.t() => Monitor.t()
        }
  def sync_replicas(target, svc, instances, deployment_id, now) do
    existing =
      for m <- group(target.env_id, svc.id), kind(m) == "replica", into: %{}, do: {rid(m), m}

    seen = MapSet.new(instances, & &1["id"])

    live =
      for %{"id" => iid} = inst <- instances, is_binary(iid), into: %{} do
        ref = %{
          "status" => inst["status"],
          "region" => inst["region"],
          "deployment_id" => deployment_id,
          "own" => svc[:own] == true,
          "last_present_ms" => now
        }

        {iid, upsert_replica(target, svc, existing[iid], {iid, ref}, now)}
      end
      |> Enum.flat_map(fn
        {iid, {:ok, m}} -> [{iid, follow(m, inst_status(instances, iid))}]
        {_iid, _error} -> []
      end)
      |> Map.new()

    for {iid, m} <- existing, not MapSet.member?(seen, iid), m.state != "retired" do
      if (m.platform_ref["last_present_ms"] || 0) < now - @absent_ms do
        {:ok, m} = Krm.set_state(m, "retired", "not in the latest deployment")
        changed(target, svc, m, "retired", m.platform_ref["status"])
      end
    end

    live
  end

  @doc """
  Whether a replica monitor of Ket's own service is in the BEAM cluster: the `clustered` the cluster strategy
  (#569) and the node info group (#572) set on it, else whether a Ket node adopted it (`self`).
  """
  @spec clustered?(Monitor.t()) :: boolean()
  def clustered?(%Monitor{platform_ref: ref} = m) do
    case (ref || %{})["clustered"] do
      b when is_boolean(b) -> b
      _ -> m.self == true
    end
  end

  # railway.replicasChanged (27 §18.2)
  defp changed(target, svc, m, change, previous) do
    ref = m.platform_ref || %{}

    Hooks.replicas_changed(
      target.env_id,
      svc,
      %{
        id: ref["replica_id"],
        region: ref["region"],
        status: ref["status"],
        deployment_id: ref["deployment_id"],
        monitor: m.name,
        node: if(m.self, do: m.name),
        clustered: if(svc[:own] == true, do: clustered?(m))
      },
      change,
      previous
    )
  end

  defp upsert_replica(target, svc, nil, {iid, ref}, now) do
    with {:ok, m} <- new_replica(target, svc, iid, ref, now) do
      changed(target, svc, m, "appeared", nil)
      {:ok, m}
    end
  end

  defp upsert_replica(target, svc, m, {_iid, ref}, _now) do
    before = m.platform_ref["status"]
    m = put_ref(m, Map.merge(m.platform_ref, drop_nil(ref)))
    if before != ref["status"], do: changed(target, svc, m, "status", before)
    {:ok, m}
  end

  defp inst_status(instances, iid),
    do: Enum.find_value(instances, &(&1["id"] == iid && &1["status"]))

  defp new_replica(target, svc, iid, ref, now) do
    ref =
      Map.merge(drop_nil(ref), %{
        "kind" => "replica",
        "replica_id" => iid,
        "service_id" => svc.id,
        "service" => svc[:name],
        "first_seen_ms" => now
      })

    create(target, svc, replica_name(svc, iid), drop_nil(ref))
  end

  @doc "The replica monitor name `rw.<slug>.<first 8 of the replica id>`."
  @spec replica_name(map(), String.t()) :: String.t()
  def replica_name(svc, iid) do
    short = iid |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "") |> String.slice(0, 8)
    "rw." <> String.slice(slug(svc[:name] || svc.id), 0, 48) <> "." <> short
  end

  # a monitor follows Railway's state unless an agent reports for it or an admin disabled it
  defp follow(%Monitor{enabled: false} = m, status) when status not in ["REMOVING", "REMOVED"],
    do: m

  defp follow(%Monitor{agent_version: v} = m, status)
       when is_binary(v) and status not in ["REMOVING", "REMOVED"],
       do: m

  defp follow(m, status) do
    {:ok, m} = Krm.set_state(m, state_of(status), "railway: #{status}")
    m
  end

  @doc "Sets a service monitor's state from its live replica monitors (`online` while one runs)."
  @spec service_state(Monitor.t(), [Monitor.t()], String.t() | nil) :: {:ok, Monitor.t()}
  def service_state(m, replicas, reason \\ nil)
  def service_state(%Monitor{enabled: false} = m, _replicas, _reason), do: {:ok, m}

  def service_state(m, replicas, reason) do
    states = Enum.map(replicas, & &1.state)

    state =
      cond do
        "online" in states -> "online"
        "pending" in states -> "pending"
        "degraded" in states -> "degraded"
        true -> "offline"
      end

    Krm.set_state(m, state, reason || "railway: #{length(replicas)} replicas")
  end

  @doc """
  Adopts Ket's own replica monitors as the self-monitors of `nodes` (`[%{replica_id, region, deployment_id,
  hostname, started_ms}]`) among `replicas` (`%{replica_id => monitor}`): `%{replica_id => monitor}` updated.
  """
  @spec adopt(map(), map(), [map()], %{String.t() => Monitor.t()}) :: %{String.t() => Monitor.t()}
  def adopt(target, svc, nodes, replicas) do
    Enum.reduce(nodes, replicas, fn node, acc ->
      case match(node, acc) do
        nil -> acc
        {iid, m} -> adopt_into(acc, iid, target, svc, node, m)
      end
    end)
  end

  defp adopt_into(acc, iid, target, svc, node, m) do
    case adopt_one(target, svc, node, m) do
      {:ok, adopted} -> Map.put(acc, iid, put_ref(adopted, node_facts(adopted, node)))
      _ -> acc
    end
  end

  defp node_facts(m, node) do
    facts = drop_nil(%{"node" => node[:node] && to_string(node[:node]), "roles" => node[:roles]})
    Map.merge(m.platform_ref || %{}, facts)
  end

  @doc "The replica of `node`: by replica id, else in its region (and deployment) first seen closest to its start."
  @spec match(map(), %{String.t() => Monitor.t()}) :: {String.t(), Monitor.t()} | nil
  def match(node, replicas) do
    case Map.fetch(replicas, node[:replica_id] || "") do
      {:ok, m} ->
        {node.replica_id, m}

      :error ->
        replicas
        |> Enum.filter(fn {_iid, m} ->
          ref = m.platform_ref

          not m.self and ref["region"] == node[:region] and
            (node[:deployment_id] == nil or ref["deployment_id"] in [nil, node[:deployment_id]])
        end)
        |> Enum.min_by(
          fn {_iid, m} ->
            abs((m.platform_ref["first_seen_ms"] || 0) - (node[:started_ms] || 0))
          end,
          fn -> nil end
        )
    end
  end

  defp adopt_one(target, svc, node, m) do
    name = "ket@" <> slug(node.hostname)

    cond do
      m.name == name ->
        {:ok, m}

      other = Repo.one(from x in Monitor, where: x.env_id == ^target.env_id and x.name == ^name) ->
        merge_into(target, svc, other, m)

      true ->
        rename(m, name)
    end
  end

  # the node's self-monitor exists: it takes the Railway fields, the replica monitor goes
  defp merge_into(target, svc, other, m) do
    if other.platform == "railway" and other.platform_ref["replica_id"] != rid(m) do
      # an older replica of the same host name: it gives the name back
      {:ok, _} =
        rename(other, unique_name(target.env_id, replica_name(svc, rid(other) || other.id)))

      rename(m, other.name)
    else
      {:ok, _} = Krm.delete_monitor(m)

      other
      |> Ecto.Changeset.change(
        platform: "railway",
        group_key: m.group_key,
        platform_ref: Map.merge(other.platform_ref || %{}, m.platform_ref),
        self: true
      )
      |> Repo.update()
    end
  end

  defp rename(m, name) do
    m
    |> Monitor.changeset(%{name: name})
    |> Ecto.Changeset.change(self: String.starts_with?(name, "ket@"))
    |> Repo.update()
  end

  @doc """
  Every Ket node of the cluster as a replica for `adopt/4`, from the node info `:pg` group (one ETS read, no API
  call): `[%{node, replica_id, region, deployment_id, roles, hostname, started_ms}]` of the nodes that run on
  Railway. `[]` off Railway; `local_nodes/0` while the group is empty (the node info process is not up).
  """
  @spec cluster_nodes() :: [map()]
  def cluster_nodes do
    if Env.current() do
      case NodeInfo.all() do
        infos when infos == %{} -> local_nodes()
        infos -> from_infos(infos)
      end
    else
      []
    end
  end

  @doc false
  # node info entries that carry Railway facts, as `adopt/4` nodes
  def from_infos(infos) do
    for {n, info} <- infos, info[:replica_id] || info[:region] do
      info
      |> Map.take([:replica_id, :region, :deployment_id, :roles, :hostname, :started_ms])
      |> Map.put(:node, n)
    end
    |> Enum.sort_by(&to_string(&1.node))
  end

  @doc """
  Ket's own replica monitors in `org_id` that are not retired (the group of `RAILWAY_SERVICE_ID`), for
  `railway_replicas.list`: `[%{replica_id, monitor_id, monitor_name, status, region, deployment_id, first_seen_ms,
  live}]`, `live` while Railway reports the replica running or starting. `[]` off Railway.
  """
  @spec own_replicas(String.t()) :: [map()]
  def own_replicas(org_id) do
    case Env.current() do
      %{service_id: sid} when is_binary(sid) ->
        gk = group_key(sid)

        from(m in Monitor,
          where: m.org_id == ^org_id and m.group_key == ^gk and m.state != "retired"
        )
        |> Repo.all()
        |> Enum.filter(&(kind(&1) == "replica"))
        |> Enum.map(fn m ->
          ref = m.platform_ref

          %{
            replica_id: ref["replica_id"],
            monitor_id: m.id,
            monitor_name: m.name,
            status: ref["status"],
            region: ref["region"],
            deployment_id: ref["deployment_id"],
            first_seen_ms: ref["first_seen_ms"],
            live: ref["status"] in ~w(RUNNING INITIALIZING RESTARTING CREATED)
          }
        end)

      _ ->
        []
    end
  end

  @doc "This node as a Ket replica (`adopt/4`), or `[]` off Railway."
  @spec local_nodes() :: [map()]
  def local_nodes do
    case Env.current() do
      %{} = rw ->
        {:ok, host} = :inet.gethostname()
        {up_ms, _} = :erlang.statistics(:wall_clock)

        [
          %{
            node: node(),
            replica_id: rw[:replica_id],
            region: rw[:region],
            deployment_id: rw[:deployment_id],
            hostname: to_string(host),
            started_ms: System.system_time(:millisecond) - up_ms
          }
        ]

      _ ->
        []
    end
  end

  @doc "Retires every monitor of a service group (untracked); they are deleted after `railway.retired_keep`."
  @spec retire_group(String.t(), String.t()) :: :ok
  def retire_group(env_id, service_id) do
    for m <- group(env_id, service_id),
        m.state != "retired",
        do: Krm.set_state(m, "retired", "untracked")

    :ok
  end

  @doc "Deletes the monitors of `platform` retired more than `keep_days` ago; returns how many."
  @spec delete_retired(DateTime.t(), pos_integer(), String.t()) :: non_neg_integer()
  def delete_retired(now, keep_days, platform \\ "railway") do
    cutoff = DateTime.add(now, -keep_days * 86_400, :second)

    from(m in Monitor,
      where: m.platform == ^platform and m.state == "retired" and m.state_changed_at < ^cutoff
    )
    |> Repo.all()
    |> Enum.count(&match?({:ok, _}, Krm.delete_monitor(&1)))
  end

  @doc "A monitor name slug: lower case `a-z0-9._-`, starting with a letter or digit, at most 40 characters."
  @spec slug(String.t()) :: String.t()
  def slug(name) do
    s =
      name
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "-")
      |> String.replace(~r/\A[^a-z0-9]+/, "")
      |> String.slice(0, 40)
      |> String.trim_trailing("-")

    if s == "", do: "service", else: s
  end

  defp create(target, svc, name, ref) do
    attrs = %{
      name: unique_name(target.env_id, name),
      description: "Railway #{ref["kind"]} of #{svc[:name] || svc.id}",
      platform: "railway",
      platform_ref: ref,
      group_key: group_key(svc.id)
    }

    case Krm.create_monitor(target, attrs, @author) do
      {:ok, m} ->
        {:ok, m}

      {:error, e} ->
        Logger.warning("Railway: monitor #{attrs.name} not created: #{inspect(error_text(e))}")
        {:error, e}
    end
  end

  defp error_text(%Ket.Error{message: m}), do: m
  defp error_text(%Ecto.Changeset{errors: e}), do: e
  defp error_text(e), do: e

  @doc "`base` as a monitor name no monitor of the env has yet: with a numeric suffix when it is taken."
  @spec unique_name(String.t(), String.t()) :: String.t()
  def unique_name(env_id, base) do
    taken =
      from(m in Monitor, where: m.env_id == ^env_id and like(m.name, ^"#{base}%"), select: m.name)
      |> Repo.all()
      |> MapSet.new()

    Enum.find([base | for(n <- 2..999, do: "#{String.slice(base, 0, 58)}-#{n}")], base, fn n ->
      not MapSet.member?(taken, n)
    end)
  end

  defp put_ref(m, ref) when ref == m.platform_ref, do: m

  defp put_ref(m, ref) do
    {:ok, m} = m |> Ecto.Changeset.change(platform_ref: ref) |> Repo.update()
    m
  end

  defp rid(m), do: m.platform_ref["replica_id"]

  defp drop_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
end
