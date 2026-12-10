defmodule Ket.Railway.Scale do
  @moduledoc """
  Scale from Ket (27 §14, ruling 4b, #571): replica count and regions of Ket's Railway service changed through the
  Railway API, with a preview, the §14.2 preflight, a `railway_scale_changes` row (`rsc_`), a watch and a rollback.

  - **Layouts** are `%{region => replicas}`; the current one comes from the environment config's
    `multiRegionConfig` of the service **[verify where the API returns it]**, else `numReplicas` in the service's
    region.
  - **Preview** (`preview/3`): the diff, refusals (no change, zero replicas, an unknown region, more than one
    replica with a single-node backend, `file://` storage or a volume, over the plan maximum or 64 nodes, replicas
    fixed in config as code unless `force`, a change in flight), warnings (sleeping, draining under 30 s, `jobs` or
    `query` outside the primary region, the WAL on ephemeral disk, config as code when forced), the role placement
    per region (`Ket.Railway.Roles`) and an approximate cost change.
  - **Apply** (`create/3`): refused while there are refusals, or warnings without `accept_warnings`; else a
    `pending` row and the `Ket.Railway.Jobs.ScaleWatch` job, in the caller's transaction.
  - **Paths.** `update` (default): `serviceInstanceUpdate` with `numReplicas` (one region, the service's own) or
    `multiRegionConfig` (removed regions as null); when neither a new deployment nor the new layout shows up within
    60 s, one `serviceInstanceRedeploy` rolls the replicas (whether the update alone does is **[verify]**).
    `staged`: one `environmentPatchCommit` with the service's `deploy.multiRegionConfig` patch, which deploys; Ket
    commits only its own patch, never changes someone else staged **[verify the patch shape]**.
  - **Watch** (`step/2`, every 10 s on a jobs node): a change is `done` only when the latest deployment runs
    exactly the new layout and every one of those replicas is a clustered Ket node (matched by replica id, else by
    deployment and region through `Ket.Cluster.NodeInfo`); `failed` when a new deployment ends `FAILED`, `CRASHED`,
    `REMOVED` or `SKIPPED`, Railway refuses the change, or after 10 minutes, with the last Railway status.
  - **Finish**: the row's state, an audit row (`railway_scale.finished`, actor `system`), a rollback that is done
    marks the change it undid `rolled_back`, `[:ket, :railway, :scale, :finished]` telemetry and the hook
    `railway.scaleApplied` (`Ket.Railway.Hooks`, #565) in the Ket env the service maps to (`source` `autoscale`
    for an `railway_autoscale:` actor, else `manual`).
  - **Other services** (27 §16 idea 8, #574): a target with `own: false` (`Ket.Railway.service_target/2`, a tracked
    service with `allow_writes`) skips what only concerns Ket's own nodes: the single-node backend, storage and WAL
    checks, the 64-node cluster limit, the far-region warnings and the role placement; its change is `done` once
    the new replicas run (no cluster join). Zero replicas stay refused for every service.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  require Logger

  alias Ket.Cluster.NodeInfo
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway
  alias Ket.Railway.{Client, Hooks, Kind, Poller, Roles, ScaleChange, Services}
  alias Ket.Railway.Jobs.ScaleWatch
  alias Ket.Repo

  @deadline_ms 600_000
  @redeploy_after_ms 60_000
  # an open change older than this lost its watch (a node gone mid-step) and no longer blocks a new one
  @stale_ms 900_000
  @poll_s 10
  @cluster_max 64
  @region_max 16
  # Railway's replica maximum per service, all regions together (27 §3.6); Enterprise has no enum value: 50
  @plan_max %{"free" => 1, "trial" => 2, "hobby" => 6, "pro" => 42}
  @other_plan_max 50
  @min_draining 30
  @region ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  @ended ~w(FAILED CRASHED REMOVED SKIPPED)
  # shortcut: Railway list prices (USD per vCPU-minute, GB-minute, GB of egress) with estimatedUsage read as the
  # month's usage in those units [verify]; switch to the usage series of #573 once they exist
  @prices %{"CPU_USAGE" => 0.000463, "MEMORY_USAGE_GB" => 0.000231, "NETWORK_TX_GB" => 0.05}

  @doc "The watch's deadline (ms)."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc """
  What Railway says about the service of `target` (`Ket.Railway.own_service/0`): its layout, latest deployment
  and replicas, the regions, the plan and the settings the preflight reads.
  """
  @spec read(map()) :: {:ok, map()} | {:error, Error.t()}
  def read(t) do
    vars = %{
      "projectId" => t.project_id,
      "environmentId" => t.environment_id,
      "serviceId" => t.service_id
    }

    with {:ok, data, _} <- Client.run(t.conn, :scale_state, vars), do: {:ok, parse(data, t)}
  end

  defp parse(data, t) do
    si = data["serviceInstance"] || %{}
    env = data["environment"] || %{}
    dep = si["latestDeployment"]
    region = si["region"] || t[:region]

    %{
      service_name: si["serviceName"],
      layout: layout_of(si, env["config"], t.service_id, region),
      deployment: dep && %{id: dep["id"], status: dep["status"], created_at: dep["createdAt"]},
      instances: instances(dep, region),
      regions:
        for(
          r <- data["regions"] || [],
          do: %{name: r["name"], country: r["country"], location: r["location"]}
        ),
      plan: get_in(data, ["project", "subscriptionType"]),
      sleeping: si["sleepApplication"] == true,
      draining_seconds: si["drainingSeconds"],
      overlap_seconds: si["overlapSeconds"],
      config_as_code: config_as_code(si),
      volume: Enum.any?(edges(env["volumeInstances"]), &(&1["serviceId"] == t.service_id))
    }
  end

  defp layout_of(si, config, service_id, region) do
    multi =
      if is_map(config),
        do: get_in(config, ["services", service_id, "deploy", "multiRegionConfig"])

    if is_map(multi) and map_size(multi) > 0 do
      for {r, v} <- multi, n = replicas_of(v), n > 0, into: %{}, do: {r, n}
    else
      if region, do: %{region => si["numReplicas"] || 1}, else: %{}
    end
  end

  defp replicas_of(%{"numReplicas" => n}) when is_integer(n), do: n
  defp replicas_of(_), do: 0

  defp instances(nil, _region), do: []

  defp instances(dep, region) do
    for i <- dep["instances"] || [],
        do: %{id: i["id"], region: i["region"] || region, status: i["status"]}
  end

  # 27 §14.2: replicas fixed in railway.json / railway.toml or IaC; the property mapping names the file per setting
  # [verify its keys]; without a mapping, a service that uses config as code counts as fixed
  defp config_as_code(si) do
    mapping = get_in(si, ["resolvedFileConfig", "propertyFileMapping"])
    file = si["railwayConfigFile"] || get_in(si, ["resolvedFileConfig", "configFile"])

    fixed =
      if is_map(mapping),
        do:
          Enum.any?(
            Map.keys(mapping),
            &String.contains?(&1, ["numReplicas", "multiRegionConfig"])
          ),
        else: si["usesConfigAsCode"] == true

    if fixed, do: file || "config as code"
  end

  defp edges(%{"edges" => e}) when is_list(e), do: for(%{"node" => n} <- e, do: n)
  defp edges(_), do: []

  @doc "The replica maximum of a Railway plan (`subscriptionType`), all regions together."
  @spec max_replicas(String.t() | nil) :: pos_integer()
  def max_replicas(plan), do: Map.get(@plan_max, plan, @other_plan_max)

  @doc """
  `railway_scale.get`: the layout, running replicas per region, each replica with its node and cluster state,
  the latest deployment, the regions, the plan and its maximum, the change in flight and the settings the
  preflight reads. `nodes` defaults to `Ket.Cluster.NodeInfo.all/0`.
  """
  @spec view(map(), map(), map() | nil) :: map()
  def view(t, st, nodes \\ nil) do
    own = own?(t)
    nodes = if own, do: nodes || NodeInfo.all(), else: %{}
    dep_id = st.deployment && st.deployment.id
    flight = in_flight(t)

    %{
      service_id: t.service_id,
      own: own,
      service_name: st.service_name,
      environment_id: t.environment_id,
      layout: st.layout,
      running: running(st.instances),
      replicas:
        for {i, node} <- match(st.instances, dep_id, nodes) do
          Map.merge(i, %{node: node && to_string(node), clustered: if(own, do: node != nil)})
        end,
      deployment: st.deployment,
      regions: st.regions,
      plan: st.plan,
      max_replicas: max_replicas(st.plan),
      in_flight: flight && change_view(flight),
      settings: %{
        sleeping: st.sleeping,
        draining_seconds: st.draining_seconds,
        overlap_seconds: st.overlap_seconds,
        config_as_code: st.config_as_code,
        volume: st.volume
      }
    }
  end

  # instances paired with the Ket node that runs them: by replica id, else a node of the deployment in its region
  defp match(instances, dep_id, nodes) do
    by_replica = for {n, i} <- nodes, i[:replica_id] != nil, into: %{}, do: {i[:replica_id], n}
    {direct, rest} = Enum.split_with(instances, &Map.has_key?(by_replica, &1.id))
    used = MapSet.new(direct, &by_replica[&1.id])

    pool =
      for {n, i} <- Enum.sort(nodes),
          n not in used,
          dep_id != nil and i[:deployment_id] == dep_id,
          do: {n, i[:region]}

    {fallback, _} = Enum.map_reduce(rest, pool, &take_node/2)

    Enum.sort_by(Enum.map(direct, &{&1, by_replica[&1.id]}) ++ fallback, fn {i, _} ->
      {i.region, i.id}
    end)
  end

  # a RUNNING instance takes the first free node of its region
  defp take_node(inst, pool) do
    case Enum.find(pool, fn {_, r} -> inst.status == "RUNNING" and r == inst.region end) do
      nil -> {{inst, nil}, pool}
      {n, _} = hit -> {{inst, n}, List.delete(pool, hit)}
    end
  end

  defp running(instances),
    do: instances |> Enum.filter(&(&1.status == "RUNNING")) |> Enum.frequencies_by(& &1.region)

  defp clustered(matches) do
    for({i, n} <- matches, n != nil and i.status == "RUNNING", do: i.region)
    |> Enum.frequencies()
  end

  # --- preview ------------------------------------------------------------------------------------------------------

  @doc """
  `railway_scale.preview`: `layout` checked against what Railway says now (`read/1`). `opts`: `force` (apply over
  config as code), `set_draining` (raise draining to 30 s in the same change), `path` (`update` or `staged`),
  `nodes`, `cost` (false skips the usage call). `{:ok, preview}` or `{:error, invalid_input}` for a bad layout.
  """
  @spec preview(map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def preview(t, layout, opts \\ []) do
    with {:ok, layout} <- normalize(layout),
         {:ok, st} <- read(t),
         do: {:ok, check(t, st, layout, opts)}
  end

  @doc "A layout: region names → integers 0..64 (zeros dropped), at most 16 regions."
  @spec normalize(term()) :: {:ok, %{String.t() => pos_integer()}} | {:error, Error.t()}
  def normalize(layout) when is_map(layout) and map_size(layout) <= @region_max do
    Enum.reduce_while(layout, {:ok, %{}}, fn {r, n}, {:ok, acc} ->
      r = to_string(r)

      cond do
        not (r =~ @region) ->
          {:halt, invalid("layout: #{inspect(r)} is not a Railway region name")}

        not (is_integer(n) and n in 0..@cluster_max) ->
          {:halt, invalid("layout.#{r}: 0..64")}

        n == 0 ->
          {:cont, {:ok, acc}}

        true ->
          {:cont, {:ok, Map.put(acc, r, n)}}
      end
    end)
  end

  def normalize(_),
    do: invalid("layout: an object of Railway region → replicas, at most 16 regions")

  defp check(t, st, layout, opts) do
    own = own?(t)
    total = total(layout)
    boot = Application.get_env(:ket, :boot, [])
    local = if own and total > 1, do: Railway.preflight(boot), else: []

    %{
      service_id: t.service_id,
      before: st.layout,
      after: layout,
      diff: diff(st.layout, layout),
      total: total,
      max_replicas: max_replicas(st.plan),
      deployment_id: st.deployment && st.deployment.id,
      path: to_string(opts[:path] || "update"),
      set_draining: opts[:set_draining] == true,
      refusals: refusals(t, st, layout, total, local, opts),
      warnings: warnings(st, layout, local, Keyword.put(opts, :own, own)),
      placement: if(own, do: placement(layout, opts[:nodes] || NodeInfo.all()), else: []),
      cost: if(opts[:cost] != false, do: cost(t, st.layout, layout))
    }
    |> then(&Map.put(&1, :ok, &1.refusals == []))
  end

  defp diff(before, after_) do
    for r <- Enum.sort(Enum.uniq(Map.keys(before) ++ Map.keys(after_))) do
      b = Map.get(before, r, 0)
      a = Map.get(after_, r, 0)
      %{region: r, before: b, after: a, delta: a - b}
    end
  end

  defp total(layout), do: layout |> Map.values() |> Enum.sum()

  defp refusals(t, st, layout, total, local, opts) do
    known = Enum.map(st.regions, & &1.name)
    max = max_replicas(st.plan)
    flight = in_flight(t)
    own = own?(t)
    volume? = st.volume or Enum.any?(local, &(&1.check == "volume"))

    [
      {layout == st.layout, "no_change", "The layout is already #{text(layout)}"},
      {total == 0, "zero_replicas", zero_message(own)},
      {flight != nil, "in_flight", flight_message(flight)},
      {total > max, "plan_max",
       "#{total} replicas are over the #{st.plan || "Railway"} plan's maximum of #{max}: pick fewer, or upgrade the plan"},
      {own and total > @cluster_max, "cluster_max",
       "#{total} replicas are over Ket's cluster limit of #{@cluster_max} nodes"},
      {total > 1 and volume?, "volume", volume_message(own)},
      {st.config_as_code != nil and opts[:force] != true, "config_as_code",
       "The replicas are set in #{st.config_as_code}, so the next deploy may undo this change: edit the config " <>
         "file, or apply anyway (force)"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, check, message} -> %{check: check, region: nil, message: message} end)
    |> Kernel.++(
      for r <- Enum.sort(Map.keys(layout)), known != [], r not in known do
        %{
          check: "unknown_region",
          region: r,
          message:
            "#{r} is not a Railway region of this project: use one of #{Enum.join(known, ", ")}"
        }
      end
    )
    |> Kernel.++(
      for %{level: "refuse", check: c} = p <- local,
          c != "volume",
          do: %{check: c, region: nil, message: p.message}
    )
  end

  defp zero_message(true),
    do:
      "Ket cannot scale its own service to zero replicas: it would stop in the middle of the change"

  defp zero_message(false),
    do: "A service keeps at least one replica: remove it in Railway instead"

  defp flight_message(nil), do: nil

  defp flight_message(c),
    do: "Change #{c.id} is still #{c.state}: wait until it is done or failed"

  defp volume_message(true),
    do:
      "A volume is attached to Ket's service and Railway runs no replicas with a volume: move KET_WAL_DIR to " <>
        "ephemeral disk and objects to S3, then detach the volume"

  defp volume_message(false),
    do:
      "A volume is attached to this service and Railway runs no replicas with a volume: detach it first"

  defp warnings(st, layout, local, opts) do
    draining = st.draining_seconds || 0
    {primary, _} = Roles.primary()

    [
      {st.sleeping, "sleeping",
       "Serverless sleeping is on: a sleeping replica leaves the cluster until a request wakes it"},
      {draining < @min_draining and opts[:set_draining] != true, "draining",
       "Draining is #{draining} s: a stopping replica may not flush its WAL; set_draining raises it to " <>
         "#{@min_draining} s in this change"},
      {st.config_as_code != nil and opts[:force] == true, "config_as_code",
       "The replicas are set in #{st.config_as_code}: the next deploy may undo this change"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, check, message} -> %{check: check, region: nil, message: message} end)
    |> Kernel.++(
      for w <- (opts[:own] && Roles.warnings(Map.keys(layout), Roles.mapping(), primary)) || [],
          do: %{check: "far_region", region: w.region, message: w.message}
    )
    |> Kernel.++(
      for %{level: "warn", check: "wal"} = p <- local,
          do: %{check: "wal", region: nil, message: p.message}
    )
  end

  defp placement(layout, nodes) do
    placed = Map.new(Roles.view(nodes).placement, &{&1.region, &1.roles})
    all = Enum.map(Ket.Config.roles(), &to_string/1)

    for {r, n} <- Enum.sort(layout),
        do: %{region: r, replicas: n, roles: Map.get(placed, r, all)}
  end

  defp cost(t, before, after_) do
    with {:ok, %{"estimatedUsage" => [_ | _] = usage}, _} <-
           Client.run(t.conn, :estimated_usage, %{"projectId" => t.project_id}),
         now when now > 0 <- total(before) do
      month =
        Enum.reduce(usage, 0.0, fn u, acc ->
          acc + (u["estimatedValue"] || 0) * Map.get(@prices, u["measurement"], 0)
        end)

      per = month / now

      %{
        approximate: true,
        basis: "project",
        month_usd: usd(month),
        per_replica_usd: usd(per),
        delta_usd: usd(per * (total(after_) - now))
      }
    else
      _ -> nil
    end
  end

  defp usd(x), do: Float.round(x * 1.0, 2)

  # --- apply --------------------------------------------------------------------------------------------------------

  @doc """
  Stores a change from a `preview` of `target`: refused (`conflict`, reason `refused` with the refusals) while it
  has refusals, `confirm_warnings` while it has warnings and `attrs.accept_warnings` is not true, `in_flight` while
  another change of the service is open. Else a `pending` row and its watch job, in the caller's transaction.
  `attrs`: `actor` (required), `reason`, `accept_warnings`, `rollback_of`.
  """
  @spec create(map(), map(), map()) :: {:ok, ScaleChange.t()} | {:error, Error.t()}
  def create(t, p, attrs) do
    cond do
      not p.ok ->
        {:error,
         Error.new(
           :conflict,
           "The scale change is refused: " <> Enum.map_join(p.refusals, "; ", & &1.message),
           %{reason: "refused", refusals: p.refusals}
         )}

      p.warnings != [] and attrs[:accept_warnings] != true ->
        {:error,
         Error.new(
           :conflict,
           "Confirm the warnings with accept_warnings: " <>
             Enum.map_join(p.warnings, "; ", & &1.message),
           %{reason: "confirm_warnings", warnings: p.warnings}
         )}

      c = in_flight(t) ->
        {:error,
         Error.new(:conflict, "Change #{c.id} is still #{c.state}", %{
           reason: "in_flight",
           change_id: c.id
         })}

      true ->
        expire_stale(t)
        insert(t, p, attrs)
    end
  end

  # open rows older than the stale limit lost their watch; failing them frees the one-open-change index
  defp expire_stale(t) do
    since = DateTime.add(DateTime.utc_now(), -@stale_ms, :millisecond)

    Repo.update_all(
      from(c in ScaleChange,
        where:
          c.integration_id == ^t.install.id and c.service_id == ^t.service_id and
            c.state in ^ScaleChange.open_states() and c.inserted_at <= ^since
      ),
      set: [state: :failed, error: "watch lost", finished_at: DateTime.utc_now()]
    )
  end

  defp insert(t, p, attrs) do
    %ScaleChange{
      integration_id: t.install.id,
      service_id: t.service_id,
      environment_id: t.environment_id,
      before: p.before,
      after: p.after,
      set_draining: p.set_draining,
      actor: attrs.actor,
      reason: attrs[:reason],
      path: Map.fetch!(%{"update" => :update, "staged" => :staged}, p.path),
      base_deployment_id: p.deployment_id,
      rollback_of: attrs[:rollback_of],
      warnings: Enum.map(p.warnings, &Map.take(&1, [:check, :region, :message]))
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:service_id, name: :railway_scale_changes_open_index)
    |> Repo.insert()
    |> case do
      {:ok, row} ->
        {:ok, _} = Oban.insert(ScaleWatch.new(%{"change_id" => row.id}))
        {:ok, row}

      # a concurrent apply stored its change first
      {:error, _} ->
        {:error,
         Error.new(:conflict, "Another change of this service is still open", %{
           reason: "in_flight"
         })}
    end
  end

  @doc "Preview and store a change in one transaction (`preview/3`, `create/3`): the path autoscale (#574) takes."
  @spec apply_layout(map(), map(), map(), keyword()) ::
          {:ok, ScaleChange.t()} | {:error, Error.t()}
  def apply_layout(t, layout, attrs, opts \\ []) do
    with {:ok, p} <- preview(t, layout, opts),
         do: Repo.transaction(fn -> t |> create(p, attrs) |> committed() end)
  end

  defp committed({:ok, row}), do: row
  defp committed({:error, e}), do: Repo.rollback(e)

  @doc "The change `id` of `target`'s install, or `not_found`."
  @spec fetch(map(), String.t()) :: {:ok, ScaleChange.t()} | {:error, Error.t()}
  def fetch(t, id) do
    with {:ok, _} <- decode(id),
         %ScaleChange{} = c <- Repo.get_by(ScaleChange, id: id, integration_id: t.install.id) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "No scale change #{id}")}
    end
  end

  @doc "Whether change `c` can be rolled back: `done` or `failed`, and not a change still open."
  @spec rollbackable(ScaleChange.t()) :: :ok | {:error, Error.t()}
  def rollbackable(%ScaleChange{state: s}) when s in [:done, :failed], do: :ok

  def rollbackable(c),
    do:
      {:error,
       Error.new(
         :conflict,
         "Change #{c.id} is #{c.state}: only a done or failed change rolls back",
         %{
           reason: "not_rollbackable"
         }
       )}

  @doc "The open change of `target`'s service (`pending`, `applying` or `waiting`, not stale), or nil."
  @spec in_flight(map()) :: ScaleChange.t() | nil
  def in_flight(t) do
    since = DateTime.add(DateTime.utc_now(), -@stale_ms, :millisecond)

    Repo.one(
      from c in ScaleChange,
        where:
          c.integration_id == ^t.install.id and c.service_id == ^t.service_id and
            c.state in ^ScaleChange.open_states() and c.inserted_at > ^since,
        order_by: [desc: c.id],
        limit: 1
    )
  end

  @doc """
  `railway_scale.changes`: changes of `target`'s install, newest first. `opts`: `state`, `service_id`, `limit` (≤ 100,
  default 20), `after` (an `rsc_` cursor). `{:ok, {rows, more?}}`.
  """
  @spec list(map(), keyword()) :: {:ok, {[ScaleChange.t()], boolean()}} | {:error, Error.t()}
  def list(t, opts \\ []) do
    limit = opts[:limit] |> Kernel.||(20) |> min(100) |> max(1)

    q =
      from c in ScaleChange,
        where: c.integration_id == ^t.install.id,
        order_by: [desc: c.id],
        limit: ^(limit + 1)

    q = if s = opts[:state], do: where(q, [c], c.state == ^s), else: q
    q = if sid = opts[:service_id], do: where(q, [c], c.service_id == ^sid), else: q

    with {:ok, q} <- after_cursor(q, opts[:after]) do
      rows = Repo.all(q)
      {:ok, {Enum.take(rows, limit), length(rows) > limit}}
    end
  end

  defp after_cursor(q, nil), do: {:ok, q}

  defp after_cursor(q, id) do
    case decode(id) do
      {:ok, _} -> {:ok, where(q, [c], c.id < ^id)}
      :error -> invalid("after: an rsc_ id")
    end
  end

  defp decode(id) do
    case Ket.ID.decode(id) do
      {:ok, {"rsc", _}} = ok -> ok
      _ -> :error
    end
  end

  @doc "A change as the Ops show it."
  @spec change_view(ScaleChange.t()) :: map()
  def change_view(%ScaleChange{} = c) do
    %{
      id: c.id,
      service_id: c.service_id,
      environment_id: c.environment_id,
      before: c.before,
      after: c.after,
      state: to_string(c.state),
      path: to_string(c.path),
      set_draining: c.set_draining,
      actor: c.actor,
      reason: c.reason,
      base_deployment_id: c.base_deployment_id,
      deployment_id: c.deployment_id,
      rollback_of: c.rollback_of,
      warnings: c.warnings || [],
      status: if(c.status == %{}, do: nil, else: c.status),
      error: c.error,
      redeployed_at: iso(c.redeployed_at),
      started_at: iso(c.started_at),
      finished_at: iso(c.finished_at),
      inserted_at: iso(c.inserted_at)
    }
  end

  # --- the watch ----------------------------------------------------------------------------------------------------

  @doc """
  One step of change `id` (`Ket.Railway.Jobs.ScaleWatch`): sends a `pending` change, watches a `waiting` one.
  `:done` once it is finished, `{:again, seconds}` to run again. `opts`: `now` (ms), `nodes`.
  """
  @spec step(String.t(), keyword()) :: :done | {:again, pos_integer()}
  def step(id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    case Repo.get(ScaleChange, id) do
      %ScaleChange{state: s} = c when s in [:pending, :applying] -> send_change(c, now)
      %ScaleChange{state: :waiting} = c -> watch(c, now, opts)
      _ -> :done
    end
  end

  defp send_change(c, now) do
    # a resend after a crash mid-call is harmless for :update (same values); for :staged it can commit the patch
    # twice, which redeploys once more to the same layout
    c = update!(c, state: :applying, started_at: c.started_at || at(now))

    with {:ok, t} <- target_for(c),
         :ok <- send_to_railway(t, c) do
      update!(c, state: :waiting)
      Logger.info("Railway: scale change #{c.id} sent (#{c.path}): #{text(c.after)}")
      {:again, @poll_s}
    else
      {:error, e} -> retry_or_fail(c, now, e)
    end
  end

  defp send_to_railway(t, %ScaleChange{path: :update} = c) do
    vars = %{
      "serviceId" => c.service_id,
      "environmentId" => c.environment_id,
      "input" => update_input(c)
    }

    case Client.run(t.conn, :service_instance_update, vars) do
      {:ok, %{"serviceInstanceUpdate" => true}, _} -> :ok
      {:ok, _, _} -> {:error, Error.new(:conflict, "Railway did not accept the change")}
      {:error, _} = e -> e
    end
  end

  defp send_to_railway(t, %ScaleChange{path: :staged} = c) do
    deploy =
      %{"multiRegionConfig" => multi(c.before, c.after)}
      |> Map.merge(if c.set_draining, do: %{"drainingSeconds" => @min_draining}, else: %{})

    vars = %{
      "environmentId" => c.environment_id,
      "patch" => %{"services" => %{c.service_id => %{"deploy" => deploy}}},
      "commitMessage" => "Ket: scale to #{text(c.after)} (#{c.id})"
    }

    case Client.run(t.conn, :environment_patch_commit, vars) do
      {:ok, %{"environmentPatchCommit" => id}, _} when is_binary(id) -> :ok
      {:ok, _, _} -> {:error, Error.new(:conflict, "Railway did not commit the change")}
      {:error, _} = e -> e
    end
  end

  @doc false
  # the serviceInstanceUpdate input: numReplicas when the service stays in its one region, else multiRegionConfig
  def update_input(c) do
    base = if c.set_draining, do: %{"drainingSeconds" => @min_draining}, else: %{}

    case Map.to_list(c.after) do
      [{r, n}] when map_size(c.before) <= 1 and (c.before == %{} or is_map_key(c.before, r)) ->
        Map.put(base, "numReplicas", n)

      _ ->
        Map.put(base, "multiRegionConfig", multi(c.before, c.after))
    end
  end

  # regions left out of the new layout are sent as null so Railway drops them
  defp multi(before, after_) do
    gone = for {r, _} <- before, not Map.has_key?(after_, r), into: %{}, do: {r, nil}
    Map.merge(gone, Map.new(after_, fn {r, n} -> {r, %{"numReplicas" => n}} end))
  end

  defp watch(c, now, opts) do
    vars = %{"environmentId" => c.environment_id, "serviceId" => c.service_id}

    with {:ok, t} <- target_for(c),
         {:ok, data, _} <- Client.run(t.conn, :scale_watch, vars) do
      observe(c, t, data, opts[:nodes] || NodeInfo.all(), now)
    else
      {:error, e} -> retry_or_fail(c, now, e)
    end
  end

  defp observe(c, t, data, nodes, now) do
    o = c |> observation(data, nodes, now) |> Map.put(:own, own?(t))

    case verdict(c, o, now) do
      {:finish, state, error} -> finish(c, state, error, o.status, o.deployment_id)
      :redeploy -> redeploy(t, c, o.status, now)
      :again -> again(c, o)
    end
  end

  defp observation(c, data, nodes, now) do
    si = data["serviceInstance"] || %{}
    dep = si["latestDeployment"] || %{}
    insts = instances(dep, si["region"])
    running = running(insts)
    clustered = insts |> match(dep["id"], nodes) |> clustered()
    new? = dep["id"] != nil and dep["id"] != c.base_deployment_id

    %{
      new?: new?,
      ended?: new? and dep["status"] in @ended,
      running: running,
      clustered: clustered,
      deployment_id: if(new? or c.deployment_id == nil, do: dep["id"], else: c.deployment_id),
      status: %{
        "deployment_id" => dep["id"],
        "deployment_status" => dep["status"],
        "running" => running,
        "clustered" => clustered,
        "checked_at" => iso(at(now))
      }
    }
  end

  defp verdict(c, o, now) do
    elapsed = now - ms(c.started_at)

    cond do
      o.ended? ->
        {:finish, :failed,
         "Deployment #{o.status["deployment_id"]} ended #{o.status["deployment_status"]}"}

      o.running == c.after and (o.clustered == c.after or not o.own) ->
        {:finish, :done, nil}

      elapsed >= @deadline_ms ->
        {:finish, :failed, "Not done after 10 minutes: #{last(o.status)}"}

      redeploy?(c, o, elapsed) ->
        :redeploy

      true ->
        :again
    end
  end

  # the update path: nothing moved for a minute, so the update alone did not roll the replicas
  defp redeploy?(c, o, elapsed),
    do:
      c.path == :update and not o.new? and o.running != c.after and c.redeployed_at == nil and
        elapsed >= @redeploy_after_ms

  defp again(c, o) do
    update!(c, status: o.status, deployment_id: o.deployment_id)
    {:again, @poll_s}
  end

  defp redeploy(t, c, status, now) do
    vars = %{"environmentId" => c.environment_id, "serviceId" => c.service_id}

    case Client.run(t.conn, :service_instance_redeploy, vars) do
      {:ok, %{"serviceInstanceRedeploy" => true}, _} ->
        update!(c, status: status, redeployed_at: at(now))
        {:again, @poll_s}

      {:ok, _, _} ->
        finish(c, :failed, "Railway did not redeploy the service", status, c.deployment_id)

      {:error, e} ->
        retry_or_fail(c, now, e)
    end
  end

  # Railway unreachable or rate limited: again until the deadline; a GraphQL error (Railway refused) or anything
  # else ends the change
  defp retry_or_fail(c, now, %Error{} = e) do
    cond do
      not transient?(e) ->
        finish(c, :failed, e.message, nil, c.deployment_id)

      now - ms(c.started_at || at(now)) >= @deadline_ms ->
        finish(c, :failed, "Not done after 10 minutes: #{e.message}", nil, c.deployment_id)

      true ->
        {:again, max(@poll_s, retry_after(e))}
    end
  end

  defp transient?(%Error{code: :rate_limited}), do: true
  defp transient?(%Error{code: :upstream_error, details: %{reason: "graphql"}}), do: false
  defp transient?(%Error{code: :upstream_error}), do: true
  defp transient?(_), do: false

  defp retry_after(%Error{details: %{retry_after: s}}) when is_integer(s), do: s
  defp retry_after(_), do: 0

  defp target_for(c) do
    with %Integration{} = i <- Repo.get(Integration, c.integration_id),
         {:ok, inst} <- Integrations.resolved(i, nil) do
      {:ok,
       %{
         conn: Kind.conn(inst),
         install: i,
         project_id: Services.location(i, c.service_id).project_id,
         environment_id: c.environment_id,
         service_id: c.service_id,
         own: Railway.own?(i.id, c.service_id)
       }}
    else
      nil -> {:error, Error.new(:conflict, "The Railway connection of this change is gone")}
      {:error, %Error{}} = e -> e
      {:error, _} -> {:error, Error.new(:conflict, "The Railway connection cannot be used")}
    end
  end

  defp finish(c, state, error, status, deployment_id) do
    c =
      update!(c,
        state: state,
        error: error,
        status: status || c.status,
        deployment_id: deployment_id,
        finished_at: DateTime.utc_now()
      )

    if state == :done and c.rollback_of do
      Repo.update_all(
        from(o in ScaleChange, where: o.id == ^c.rollback_of and o.state in [:done, :failed]),
        set: [state: :rolled_back, updated_at: DateTime.utc_now()]
      )
    end

    audit(c)
    scale_applied(c)

    :telemetry.execute(
      [:ket, :railway, :scale, :finished],
      %{
        duration_ms:
          if(c.started_at, do: DateTime.diff(c.finished_at, c.started_at, :millisecond), else: 0)
      },
      %{change: change_view(c)}
    )

    log = "Railway: scale change #{c.id} #{state}: #{text(c.before)} → #{text(c.after)}"
    if state == :done, do: Logger.info(log), else: Logger.warning(log <> " (#{error})")
    :done
  end

  defp audit(c) do
    with %Integration{org_id: org} <- Repo.get(Integration, c.integration_id) do
      Ket.Audit.record(%{
        org_id: org,
        actor_kind: "system",
        actor_id: "railway_scale",
        op: "railway_scale.finished",
        resource_type: "railway_scale",
        resource_id: c.id,
        changes: %{
          state: ["waiting", to_string(c.state)],
          layout: [c.before, c.after],
          deployment_id: [c.base_deployment_id, c.deployment_id],
          error: [nil, c.error]
        }
      })
    end
  end

  defp scale_applied(c) do
    with %Integration{} = i <- Repo.get(Integration, c.integration_id) do
      env = (i.config["service_envs"] || %{})[c.service_id] || Poller.default_env(i)

      source =
        if String.starts_with?(c.actor || "", "railway_autoscale:"),
          do: "autoscale",
          else: "manual"

      svc = %{id: c.service_id, own: Railway.own?(i.id, c.service_id)}
      view = change_view(c)

      Hooks.scale_applied(
        env,
        svc,
        Map.take(view, [:id, :state, :before, :after, :error]),
        source
      )
    end
  end

  defp update!(c, changes), do: c |> Ecto.Changeset.change(changes) |> Repo.update!()

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp last(status) do
    "deployment #{status["deployment_id"] || "none"} #{status["deployment_status"] || "?"}, running " <>
      "#{text(status["running"])}, clustered #{text(status["clustered"])}"
  end

  @doc false
  def text(layout) when layout == %{}, do: "none"

  def text(layout),
    do: layout |> Enum.sort() |> Enum.map_join(", ", fn {r, n} -> "#{r}: #{n}" end)

  defp at(ms), do: DateTime.from_unix!(ms * 1000, :microsecond)
  defp ms(%DateTime{} = d), do: DateTime.to_unix(d, :millisecond)
  defp iso(nil), do: nil
  defp iso(%DateTime{} = d), do: DateTime.to_iso8601(d)

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  # targets built before #574 have no `own`: Ket's own service
  defp own?(t), do: Map.get(t, :own, true)
end
