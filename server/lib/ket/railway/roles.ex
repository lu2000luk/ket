defmodule Ket.Railway.Roles do
  @moduledoc """
  Region roles on Railway (27 §13, #570; amends 01 §7.1's one-region rule). Ket's replicas may run in several
  Railway regions and still form one cluster; the instance setting `railway.region_roles` maps a region to a
  `KET_ROLES` value, and `railway.primary_region` names the region the app DB lives in.

  - **Boot** (`boot_region/2`, `at_boot/2`): a node with `KET_ROLES` unset and `RAILWAY_REPLICA_REGION` set reads
    its roles from the setting after the migrations and the stored instance settings, before the role subtrees
    start (`Ket.Application`); a region not in the map runs `all`. Single-node backends (a local SQLite app DB,
    DuckDB) and nodes without an app DB keep `all`.
  - **Changes** (`update/1`) apply on the next start of each replica; `restart/0` restarts Ket's latest deployment
    through the instance connection (`deploymentRestart`).
  - **Warnings** (`warnings/3`): a region outside the primary one that runs `jobs` or `query` reaches the app DB
    across regions. The `edge` preset (`edge,api,ai,scripts`: the hot paths that read ETS snapshots and write the
    WAL locally) is offered for every region outside the primary one. #571's scale preview reuses `warnings/3`.
  """
  require Logger

  alias Ket.Cluster.NodeInfo
  alias Ket.Config
  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Railway
  alias Ket.Railway.{Client, Env, Kind}

  @map_key "railway.region_roles"
  @primary_key "railway.primary_region"
  @edge_preset "edge,api,ai,scripts"
  # Railway's regions (27 §3.6); mapped regions and regions replicas run in are listed too
  @regions ~w(us-west2 us-east4-eqdc4a europe-west4-drams3a asia-southeast1-eqsg3a)
  @far [:jobs, :query]
  @max_regions 32
  @region ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/

  @doc "Railway's regions (27 §3.6)."
  @spec regions() :: [String.t()]
  def regions, do: @regions

  @doc "The roles of the `edge` preset for regions outside the primary one."
  @spec edge_preset() :: String.t()
  def edge_preset, do: @edge_preset

  # --- boot ---------------------------------------------------------------------------------------------------------

  @doc """
  The region whose roles this node takes from `railway.region_roles` at boot, or nil: `KET_ROLES` set, not on
  Railway (or `KET_RAILWAY=off`), no replica region, no app DB, or a single-node backend.
  """
  @spec boot_region(keyword(), map()) :: String.t() | nil
  def boot_region(boot, env \\ System.get_env()) do
    with %{region: region} when is_binary(region) <- Env.read(env),
         true <- blank?(env["KET_ROLES"]),
         url when is_binary(url) <- boot[:app_db_url],
         false <- Env.local_app_db?(url) or boot[:analytics_db] == :duckdb do
      region
    else
      _ -> nil
    end
  end

  @doc """
  `boot` with the roles `railway.region_roles` gives `region` (`all` when unmapped, invalid or unreadable) and
  `roles_source` (`"region"` or `"default"`). Needs `Ket.Repo` started.
  """
  @spec at_boot(keyword(), String.t()) :: keyword()
  def at_boot(boot, region) do
    {roles, source} =
      case roles_for(mapping(), region) do
        nil -> {Config.roles(), "default"}
        roles -> {roles, "region"}
      end

    roles = Config.with_implied_state(roles)

    Logger.info(
      "Railway region #{region}: roles #{Enum.join(roles, ",")} (" <>
        if(source == "region", do: "railway.region_roles", else: "unmapped: all") <> ")"
    )

    Keyword.merge(boot, roles: roles, roles_source: source)
  rescue
    e ->
      Logger.warning(
        "Railway region roles not read (#{Exception.message(e)}): this node runs every role"
      )

      Keyword.put(boot, :roles_source, "default")
  end

  # --- settings -----------------------------------------------------------------------------------------------------

  @doc "`railway.region_roles`: region → `KET_ROLES` value."
  @spec mapping() :: %{String.t() => String.t()}
  def mapping, do: Railway.setting(@map_key, %{})

  @doc "`railway.primary_region` as stored, or nil."
  @spec primary_region() :: String.t() | nil
  def primary_region, do: Railway.setting(@primary_key)

  @doc """
  The effective primary region: the stored one (`"setting"`), else this replica's region (`"this_node"`, the
  replica that connects first stores it), else nil.
  """
  @spec primary() :: {String.t() | nil, String.t() | nil}
  def primary do
    case primary_region() do
      nil ->
        case Env.current() do
          %{region: r} when is_binary(r) -> {r, "this_node"}
          _ -> {nil, nil}
        end

      p ->
        {p, "setting"}
    end
  end

  @doc "Stores this replica's region as the primary region when none is stored (on the first connection)."
  @spec default_primary() :: :ok
  def default_primary do
    case {primary_region(), Env.current()} do
      {nil, %{region: r}} when is_binary(r) -> Railway.put_setting(@primary_key, r)
      _ -> :ok
    end
  end

  # --- view ---------------------------------------------------------------------------------------------------------

  @doc """
  `railway_roles.get`: the mapping, the primary region, every region with the roles it gets, the nodes with their
  roles (and whether a restart would change them), this node, the presets and the far-region warnings. `nodes`
  defaults to `Ket.Cluster.NodeInfo.all/0`.
  """
  @spec view(%{node() => map()} | nil) :: map()
  def view(nodes \\ nil) do
    nodes = nodes || NodeInfo.all()
    map = mapping()
    {primary, source} = primary()
    node_regions = for {_, %{region: r}} <- nodes, is_binary(r), uniq: true, do: r
    extra = (Map.keys(map) ++ node_regions) |> Enum.uniq() |> Enum.reject(&(&1 in @regions))
    regions = @regions ++ Enum.sort(extra)

    %{
      region_roles: map,
      primary_region: primary,
      primary_region_source: source,
      placement:
        for r <- regions do
          %{
            region: r,
            roles: names(placed(map, r)),
            mapped: Map.has_key?(map, r),
            primary: r == primary,
            nodes: Enum.count(nodes, fn {_, i} -> i[:region] == r end)
          }
        end,
      nodes: Enum.map(Enum.sort(nodes), &node_view(&1, map)),
      this_node: this_node(),
      presets: [
        %{
          id: "edge",
          roles: @edge_preset,
          regions: Enum.reject(regions, &(&1 == primary)),
          description: "outside the primary region: the hot paths, no jobs or query"
        }
      ],
      warnings: warnings(Enum.uniq(Map.keys(map) ++ node_regions), map, primary)
    }
  end

  defp node_view({node, info}, map) do
    source = info[:roles_source]
    expected = if info[:region] && source != "env", do: names(placed(map, info[:region]))

    %{
      node: to_string(node),
      region: info[:region],
      replica_id: info[:replica_id],
      roles: info[:roles] || [],
      roles_source: source,
      expected_roles: expected,
      restart_needed: expected != nil and Enum.sort(expected) != Enum.sort(info[:roles] || []),
      self: node == node()
    }
  end

  defp this_node do
    boot = Application.get_env(:ket, :boot, [])
    rw = Env.current()

    %{
      node: to_string(node()),
      region: rw && rw.region,
      roles: Enum.map(boot[:roles] || [], &to_string/1),
      source: roles_source(boot)
    }
  end

  @doc "How this node got its roles: `env` (KET_ROLES), `region` (railway.region_roles) or `default` (all)."
  @spec roles_source(keyword(), map()) :: String.t()
  def roles_source(boot, env \\ System.get_env()) do
    cond do
      not blank?(env["KET_ROLES"]) -> "env"
      boot[:roles_source] -> boot[:roles_source]
      true -> "default"
    end
  end

  @doc """
  Far-region warnings (27 §13, §14.2): every region of `regions` other than `primary` whose placement (`map`, `all`
  when unmapped) runs `jobs` or `query`. Empty without a primary region.
  """
  @spec warnings([String.t()], map(), String.t() | nil) :: [map()]
  def warnings(_regions, _map, nil), do: []

  def warnings(regions, map, primary) do
    regions
    |> Enum.sort()
    |> Enum.reject(&(&1 == primary))
    |> Enum.flat_map(fn r ->
      case Enum.filter(placed(map, r), &(&1 in @far)) do
        [] -> []
        far -> [far_warning(r, names(far), primary)]
      end
    end)
  end

  defp far_warning(region, far, primary),
    do: %{
      region: region,
      roles: far,
      message:
        "#{region} runs #{Enum.join(far, " and ")} outside the primary region #{primary}, " <>
          "so they reach the app DB across regions; the edge preset (#{@edge_preset}) keeps the hot paths there"
    }

  # --- update -------------------------------------------------------------------------------------------------------

  @doc """
  `railway_roles.update`: merges `region_roles` (region → roles; nil or "" removes the region), sets
  `primary_region` when the key is given (nil goes back to the default), and with `preset: "edge"` maps every
  region of `preset_regions` (default: the regions of the view) outside the primary region to the edge roles.
  Values are canonical role lists (`all` or names in `KET_ROLES` order). `{:ok, view, audit changes}`.
  """
  @spec update(map()) :: {:ok, map(), map()} | {:error, Error.t()}
  def update(attrs) do
    old_map = mapping()
    old_primary = primary_region()

    with {:ok, changes} <- normalize(attrs[:region_roles] || %{}),
         {:ok, primary} <- new_primary(attrs, old_primary),
         map = merge(old_map, changes),
         effective = primary || elem(primary(), 0),
         {:ok, map} <- preset(map, attrs, effective),
         :ok <- limit(map),
         :ok <- coverage(map, effective, NodeInfo.all()) do
      Railway.put_setting(@map_key, if(map == %{}, do: nil, else: map))
      if Map.has_key?(attrs, :primary_region), do: Railway.put_setting(@primary_key, primary)

      diff =
        %{region_roles: [old_map, map], primary_region: [old_primary, primary]}
        |> Map.reject(fn {_, [a, b]} -> a == b end)

      {:ok, view(), diff}
    end
  end

  defp normalize(changes) when is_map(changes) do
    Enum.reduce_while(changes, {:ok, %{}}, fn {region, raw}, {:ok, acc} ->
      region = to_string(region)

      with :ok <- region!(region),
           {:ok, value} <- canonical(raw) do
        {:cont, {:ok, Map.put(acc, region, value)}}
      else
        {:error, msg} -> {:halt, {:error, invalid("region_roles.#{region}: #{msg}")}}
      end
    end)
  end

  defp canonical(raw) when raw in [nil, ""], do: {:ok, nil}

  defp canonical(raw) when is_binary(raw) do
    with {:ok, roles} <- Config.parse_setting(:roles, raw) do
      {:ok, canonical_text(roles)}
    end
  end

  defp canonical(_), do: {:error, "a KET_ROLES value"}

  defp canonical_text(roles) do
    if Enum.sort(roles) == Enum.sort(Config.roles()),
      do: "all",
      else: Config.roles() |> Enum.filter(&(&1 in roles)) |> names() |> Enum.join(",")
  end

  defp new_primary(attrs, old) do
    case Map.fetch(attrs, :primary_region) do
      :error ->
        {:ok, old}

      {:ok, p} when p in [nil, ""] ->
        {:ok, nil}

      {:ok, p} ->
        case region!(p) do
          :ok -> {:ok, p}
          {:error, msg} -> {:error, invalid("primary_region: #{msg}")}
        end
    end
  end

  defp merge(map, changes) do
    Enum.reduce(changes, map, fn
      {r, nil}, acc -> Map.delete(acc, r)
      {r, v}, acc -> Map.put(acc, r, v)
    end)
  end

  defp preset(_map, %{preset: "edge"}, nil) do
    {:error,
     invalid("the edge preset needs a primary region: set primary_region", %{
       reason: "no_primary_region"
     })}
  end

  defp preset(map, %{preset: "edge"} = attrs, primary) do
    regions = attrs[:preset_regions] || Enum.map(view().placement, & &1.region)

    case Enum.find(regions, &(region!(&1) != :ok)) do
      nil ->
        {:ok,
         Enum.reduce(regions, map, fn
           ^primary, acc -> acc
           r, acc -> Map.put(acc, r, @edge_preset)
         end)}

      bad ->
        {:error, invalid("preset_regions: #{inspect(bad)} is not a region name")}
    end
  end

  defp preset(map, _attrs, _primary), do: {:ok, map}

  defp limit(map) when map_size(map) > @max_regions,
    do: {:error, invalid("at most #{@max_regions} regions")}

  defp limit(_map), do: :ok

  @required ~w(api jobs)

  # refuses a mapping under which no replica would run api (the dashboard and app API, so it could not be undone
  # from Ket) or jobs: the regions replicas run in (env-pinned nodes keep their roles), else the primary region
  @doc false
  @spec coverage(map(), String.t() | nil, %{node() => map()}) :: :ok | {:error, Error.t()}
  def coverage(map, primary, nodes) do
    mapped = for {_, %{region: r} = i} <- nodes, is_binary(r), i[:roles_source] != "env", do: r

    pinned =
      for {_, %{roles_source: "env"} = i} <- nodes, role <- i[:roles] || [], do: to_string(role)

    regions = if mapped == [], do: Enum.reject([primary], &is_nil/1), else: Enum.uniq(mapped)
    running = pinned ++ Enum.flat_map(regions, &names(placed(map, &1)))

    case {regions ++ pinned, Enum.reject(@required, &(&1 in running))} do
      {[], _} ->
        :ok

      {_, []} ->
        :ok

      {_, [role | _] = missing} ->
        {:error,
         invalid(
           "no replica would run #{Enum.join(missing, " or ")}: keep #{Enum.join(missing, " and ")} in at least " <>
             "one region replicas run in (#{Enum.join(regions, ", ")})",
           %{reason: "no_#{role}"}
         )}
    end
  end

  defp region!(r) when is_binary(r),
    do: if(r =~ @region, do: :ok, else: {:error, "a Railway region name"})

  defp region!(_), do: {:error, "a Railway region name"}

  # --- restart ------------------------------------------------------------------------------------------------------

  @doc """
  The client connection and the latest deployment of Ket's service (through the instance connection), for
  "restart replicas now". `{:error, conflict}` when Ket is not on Railway or not connected.
  """
  @spec restart_target() ::
          {:ok, %{conn: Client.conn(), deployment_id: String.t()}} | {:error, Error.t()}
  def restart_target do
    with {:ok, rw} <- on_railway(),
         {:ok, i} <- connected(),
         {:ok, inst} <- Integrations.resolved(i, nil),
         conn = Kind.conn(inst),
         {:ok, data, _} <-
           Client.run(conn, :latest_deployment, %{
             "environmentId" => i.config["environment_id"] || rw.environment_id,
             "serviceId" => rw.service_id
           }) do
      case get_in(data, ["serviceInstance", "latestDeployment", "id"]) do
        id when is_binary(id) ->
          {:ok, %{conn: conn, deployment_id: id}}

        _ ->
          {:error,
           Error.new(:conflict, "Ket's service has no deployment to restart", %{
             reason: "no_deployment"
           })}
      end
    end
  end

  @doc "Restarts the deployment `restart_target/0` found (`deploymentRestart`): every replica restarts."
  @spec restart(%{conn: Client.conn(), deployment_id: String.t()}) :: :ok | {:error, Error.t()}
  def restart(%{conn: conn, deployment_id: id}) do
    case Client.run(conn, :deployment_restart, %{"id" => id}) do
      {:ok, %{"deploymentRestart" => true}, _} ->
        :ok

      {:ok, _, _} ->
        {:error, Error.new(:upstream_error, "Railway did not restart the deployment")}

      {:error, _} = e ->
        e
    end
  end

  defp on_railway do
    case Env.current() do
      %{service_id: s} = rw when is_binary(s) ->
        {:ok, rw}

      _ ->
        {:error, Error.new(:conflict, "Ket does not run on Railway", %{reason: "not_on_railway"})}
    end
  end

  defp connected do
    case Railway.connection() do
      nil ->
        {:error,
         Error.new(:conflict, "Connect Ket to Railway first (railway.connect)", %{
           reason: "not_connected"
         })}

      i ->
        {:ok, i}
    end
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  # the roles `region` runs under `map` (atoms, without the implied state)
  defp placed(map, region), do: roles_for(map, region) || Config.roles()

  defp roles_for(map, region) do
    with raw when is_binary(raw) <- map[region],
         {:ok, roles} <- Config.parse_setting(:roles, raw) do
      roles
    else
      nil ->
        nil

      {:error, msg} ->
        Logger.warning("railway.region_roles: #{region}: #{msg}")
        nil
    end
  end

  defp names(roles), do: Enum.map(roles, &to_string/1)

  defp invalid(msg, details \\ %{}), do: Error.new(:invalid_input, msg, details)

  defp blank?(v), do: v == nil or String.trim(v) == ""
end
