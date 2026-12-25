defmodule Ket.Grafana do
  @moduledoc """
  Grafana dashboards generated and synced (26 §17, R-45, #559) on a `grafana` install with the `dashboard_sink`
  capability (`Ket.Integrations.Kinds.Grafana`; its `api/4` makes every call).

    * **Data sources** (`provision_datasources/3`): "Ket Prometheus", "Ket Loki" and "Ket Tempo" of the env
      (`/obs/v1/e/<env_id>/…`, uids `ket-prom-<env>`, `ket-loki-<env>`, `ket-tempo-<env>`) created or updated
      through Grafana's data source API, with a newly minted `sat` read key (`analytics:read` on the env, surface
      `obs`) in `secureJsonData` and the trace-to-logs, trace-to-metrics, service map and derived-field links of
      the file snippet (`Ket.Obs.Snippets`). The previous key of that install and env is revoked; its id is kept
      in the install's `cursor` (`grafana_keys`).
    * **Dashboards** (`Ket.Grafana.Generate`): `preview/2` lists what `generate/4` creates (the dashboards and the
      product metrics the `ai` and `scripts` dashboards read, with the cardinality guard's numbers);
      `generate/4` creates the missing `grafana_dashboards` rows (`gfd_`), with `create_metrics` the product
      metrics, and syncs.
    * **Sync** (`sync/3`, the hourly `Ket.Grafana.Sync` job and "Sync now"): regenerates each dashboard, checks
      Grafana's copy (`GET /api/dashboards/uid/<uid>`) and pushes (`POST /api/dashboards/db`, `overwrite`,
      `message: "Updated by Ket"`, into the install's folder, created when missing) when the JSON changed or the
      dashboard is gone. A version that differs from the one Ket pushed is a drift, handled by the dashboard's
      policy: `overwrite` pushes (Grafana's history keeps the edit), `keep_theirs` detaches, `copy` pushes to
      `<uid>-ket` and leaves theirs (state `drifted`). `drift` keeps the changed paths. A job push waits 60 s
      after the last one of that dashboard.
    * **Live push** (`Ket.Grafana.LivePush`): with `live_push` on, the install's `live_metrics` KRM series go to
      Grafana Live every second and the node dashboard gains streaming panels.

  Any dashboard of a project also moves both ways as Grafana JSON (26 §19, #560): `Ket.Grafana.Export` writes one
  (`dashboards.export_grafana`), `Ket.Grafana.Import` reads one (`dashboards.import_grafana`, `import_grafana_preview`).

  Seams: the dashboards regenerate hourly and on "Sync now" (shortcut: no trigger on monitor or runtime changes
  yet, the hourly job picks them up); the Nodes page links (`/nodes`) are #557's route.
  """
  use Boundary,
    deps: [
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Insights,
      Ket.Integrations,
      Ket.Keys,
      Ket.Krm,
      Ket.Obs,
      Ket.Obs.Tiles,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [Dashboard, Export, Generate, Import, LivePush, Sync]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Error, Integrations, Keys, Repo, Tenancy}
  alias Ket.Grafana.{Dashboard, Generate, Sync}
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds.Grafana, as: Kind
  alias Ket.Obs.{ProductMetric, ProductMetrics, PromQL, Settings}

  @throttle_ms 60_000
  @max_dashboards 50
  @max_changes 50
  @volatile ~w(id version iteration)

  @doc "Oban: the hourly sync (`Ket.Grafana.Sync`) on the `integrations` queue."
  def jobs, do: [crontab: [Sync.cron()]]

  @doc "Children of every node: the Grafana Live push (`Ket.Grafana.LivePush`)."
  def child_specs(opts), do: [{Ket.Grafana.LivePush, opts}]

  # --- installs -----------------------------------------------------------------------------------------------------

  @doc """
  The `grafana` install `ref` seen from the env target, resolved for that env (`Ket.Integrations.resolved/2`):
  `invalid_input` when it is another kind or lacks `dashboard_sink`.
  """
  @spec install(map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def install(target, ref) do
    with {:ok, i} <- Integrations.get(target, ref),
         :ok <- sink?(i) do
      Integrations.resolved(i, target.env_id)
    end
  end

  defp sink?(%Integration{kind: "grafana", provides: p}) when is_list(p) do
    if "dashboard_sink" in p,
      do: :ok,
      else: invalid("the install does not provide dashboard_sink: add it to its capabilities")
  end

  defp sink?(_i), do: invalid("not a grafana install")

  # --- dashboards ---------------------------------------------------------------------------------------------------

  @doc "A page of the env's generated dashboards by key, optionally of one install (`integration_id`)."
  @spec list(String.t(), keyword()) ::
          {:ok, {[Dashboard.t()], String.t() | nil}} | {:error, term()}
  def list(env_id, opts) do
    q = from(d in Dashboard, where: d.env_id == ^env_id)

    q =
      if opts[:integration_id],
        do: from(d in q, where: d.integration_id == ^opts[:integration_id]),
        else: q

    q = if opts[:state], do: from(d in q, where: d.state == ^opts[:state]), else: q
    Repo.Page.query(q, [asc: :key, asc: :id], opts[:limit], opts[:after])
  end

  @doc "One generated dashboard of the env by `gfd_` id, or `not_found`."
  @spec get(String.t(), String.t()) :: {:ok, Dashboard.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- Ket.ID.decode(id, "gfd"),
         %Dashboard{} = d <-
           Repo.one(from(d in Dashboard, where: d.env_id == ^env_id and d.id == ^id)) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "Grafana dashboard not found")}
    end
  end

  @doc """
  What `generate/4` would do for install `inst` in `env`: `%{dashboards: [%{key, title, uid, exists, state}],
  product_metrics: [%{name, source, measure, labels, family, exists, estimate}], env_series, env_cap}`.
  """
  @spec preview(map(), map(), keyword()) :: map()
  def preview(inst, env, opts \\ []) do
    have = rows(inst.id, env.id) |> Map.new(&{&1.key, &1})
    existing = existing_metrics(env.id)

    dashboards =
      for d <- Generate.dashboards(context(inst, env, opts)) do
        row = have[d.key]
        %{key: d.key, title: d.title, uid: d.uid, exists: row != nil, state: row && row.state}
      end

    metrics =
      for {_key, defs} <- Generate.product_metrics(), m <- defs do
        unit = ProductMetrics.Sources.measure(m.source, m.measure).unit

        Map.merge(m, %{
          family: ProductMetrics.family(m.name, unit),
          exists: Map.has_key?(existing, m.name),
          estimate: ProductMetrics.estimate(m)
        })
      end

    %{
      dashboards: dashboards,
      product_metrics: Enum.sort_by(metrics, & &1.name),
      env_series: used_series(env.id),
      env_cap: Settings.of(env)["product_series"]
    }
  end

  @doc """
  Creates the missing dashboard rows of install `inst` in `env` (all keys, or `keys`) with the install's
  `drift_policy`, the missing product metrics with `create_metrics`, then syncs (`sync/3`, forced). At most 50
  generated dashboards per install. `author` is the `<kind>:<id>` of the caller. `{:ok, %{created,
  metrics_created, results}}`.
  """
  @spec generate(map(), map(), map(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def generate(inst, env, params, author) do
    ctx = context(inst, env, params[:opts] || [])
    gen = Generate.dashboards(ctx)
    wanted = params[:keys]
    gen = if wanted in [nil, []], do: gen, else: Enum.filter(gen, &(&1.key in wanted))
    have = rows(inst.id, env.id) |> Map.new(&{&1.key, &1})
    new = Enum.reject(gen, &Map.has_key?(have, &1.key))

    with :ok <- dashboard_cap(inst.id, length(new)),
         {:ok, metrics} <- create_metrics(params[:create_metrics] == true, env, author) do
      policy = policy(inst.config["drift_policy"])

      created =
        for d <- new do
          Repo.insert!(%Dashboard{
            integration_id: inst.id,
            env_id: env.id,
            key: d.key,
            title: d.title,
            uid: d.uid,
            policy: policy,
            created_by: author
          })
        end

      with {:ok, results} <- sync(inst, env, Keyword.merge([force: true], params[:opts] || [])) do
        {:ok, %{created: length(created), metrics_created: metrics, results: results}}
      end
    end
  end

  defp dashboard_cap(int_id, adding) do
    have = Repo.aggregate(from(d in Dashboard, where: d.integration_id == ^int_id), :count)

    if have + adding <= @max_dashboards,
      do: :ok,
      else: invalid("at most #{@max_dashboards} generated dashboards per Grafana install")
  end

  defp policy(p) when is_binary(p), do: if(p in Dashboard.policies(), do: p, else: "overwrite")
  defp policy(_p), do: "overwrite"

  defp existing_metrics(env_id),
    do:
      from(m in ProductMetric, where: m.env_id == ^env_id, select: {m.name, m.enabled})
      |> Repo.all()
      |> Map.new()

  defp used_series(env_id),
    do:
      from(m in ProductMetric, where: m.env_id == ^env_id and m.enabled)
      |> Repo.all()
      |> Enum.map(&ProductMetrics.estimate/1)
      |> Enum.sum()

  defp create_metrics(false, _env, _author), do: {:ok, []}

  defp create_metrics(true, env, author) do
    existing = existing_metrics(env.id)

    Generate.product_metrics()
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.reject(&Map.has_key?(existing, &1.name))
    |> Enum.reduce_while({:ok, []}, fn m, {:ok, acc} ->
      case ProductMetrics.create(%{env_id: env.id, env: env}, m, author) do
        {:ok, pm} -> {:cont, {:ok, [pm.name | acc]}}
        {:error, e} -> {:halt, {:error, e}}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, Enum.reverse(names)}
      error -> error
    end
  end

  @doc "Sets a dashboard's drift `policy`; a `detached` dashboard set to `overwrite` or `copy` is attached again."
  @spec update(Dashboard.t(), map()) :: {:ok, Dashboard.t()} | {:error, Error.t()}
  def update(%Dashboard{} = d, %{policy: p}) when is_binary(p) do
    if p in Dashboard.policies() do
      state = if d.state == "detached" and p != "keep_theirs", do: "pending", else: d.state
      d |> Ecto.Changeset.change(policy: p, state: state) |> Repo.update()
    else
      invalid("policy must be one of #{Enum.join(Dashboard.policies(), ", ")}")
    end
  end

  def update(%Dashboard{} = d, _attrs), do: {:ok, d}

  @doc "Stops pushing a dashboard (state `detached`); Grafana's copy stays."
  @spec detach(Dashboard.t()) :: {:ok, Dashboard.t()}
  def detach(%Dashboard{} = d), do: d |> Ecto.Changeset.change(state: "detached") |> Repo.update()

  @doc """
  Deletes a generated dashboard's row; unless `keep_in_grafana`, also the dashboard in Grafana (a missing one is
  fine). `{:ok, dashboard}`.
  """
  @spec delete(map() | nil, Dashboard.t(), boolean()) ::
          {:ok, Dashboard.t()} | {:error, Error.t()}
  def delete(inst, %Dashboard{} = d, keep?) do
    with :ok <- if(keep? or inst == nil, do: :ok, else: delete_remote(inst, d.uid)) do
      Repo.delete(d)
    end
  end

  defp delete_remote(inst, uid) do
    case Kind.api(inst, "DELETE", "/api/dashboards/uid/" <> URI.encode(uid), nil) do
      {:ok, s, _} when s in 200..299 or s == 404 -> :ok
      {:ok, s, body} -> {:error, Error.new(:unavailable, "Grafana: " <> message(s, body))}
      {:error, msg} -> {:error, Error.new(:unavailable, "Grafana: " <> msg)}
    end
  end

  # --- sync ---------------------------------------------------------------------------------------------------------

  @doc """
  Syncs the dashboards of install `inst` in `env`: all of them, or `only: id` (which also re-attaches a detached
  one). `force: true` skips the 60 s push spacing. `{:ok, [%{id, key, uid, state, action, error}]}`; a dashboard's
  failure is in its row (`state: error`), the folder's fails the call.
  """
  @spec sync(map(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def sync(inst, env, opts \\ []) do
    only = opts[:only]
    rows = rows(inst.id, env.id) |> Enum.filter(&(only == nil or &1.id == only))

    rows =
      Enum.filter(rows, &(&1.state != "detached" or &1.id == only))

    if rows == [] do
      {:ok, []}
    else
      gen = inst |> context(env, opts) |> Generate.dashboards() |> Map.new(&{&1.key, &1})

      with {:ok, folder} <- ensure_folder(inst) do
        now = DateTime.utc_now()

        {:ok,
         for row <- rows do
           case gen[row.key] do
             nil -> result(row, "skipped", nil)
             d -> sync_one(inst, row, d.json, folder, now, opts[:force] == true)
           end
         end}
      end
    end
  end

  defp sync_one(inst, row, json, folder, now, force?) do
    hash = Generate.hash(json)

    case Kind.api(inst, "GET", "/api/dashboards/uid/" <> URI.encode(row.uid), nil) do
      {:ok, 404, _} ->
        push(inst, row, json, hash, folder, %{})

      {:ok, 200, %{"dashboard" => theirs}} ->
        compare(inst, row, json, hash, folder, theirs, now, force?)

      {:ok, s, body} ->
        failed(row, message(s, body), now)

      {:error, msg} ->
        failed(row, msg, now)
    end
  end

  # Grafana has the dashboard: drift when its version moved since Ket's push, else push a changed generation
  defp compare(inst, row, json, hash, folder, theirs, now, force?) do
    theirs_v = theirs["version"]

    cond do
      row.last_pushed_version != nil and theirs_v != row.last_pushed_version ->
        drift(inst, row, json, hash, folder, theirs, now)

      hash != row.last_pushed_hash and (force? or due?(row, now)) ->
        push(inst, row, json, hash, folder, %{})

      hash != row.last_pushed_hash ->
        row |> checked(theirs_v, now) |> result("throttled", nil)

      true ->
        row |> checked(theirs_v, now, state: settled(row)) |> result("unchanged", nil)
    end
  end

  defp due?(%{last_pushed_at: nil}, _now), do: true
  defp due?(%{last_pushed_at: at}, now), do: DateTime.diff(now, at, :millisecond) >= @throttle_ms

  defp settled(%{state: "drifted"}), do: "drifted"
  defp settled(_row), do: "synced"

  defp drift(inst, row, json, hash, folder, theirs, now) do
    record = %{
      "detected_at" => DateTime.to_iso8601(now),
      "pushed_version" => row.last_pushed_version,
      "grafana_version" => theirs["version"],
      "changes" => changes(json, theirs)
    }

    case {row.policy, String.ends_with?(row.uid, "-ket")} do
      {"keep_theirs", _} ->
        row
        |> Ecto.Changeset.change(
          state: "detached",
          grafana_version: theirs["version"],
          checked_at: now,
          drift: Map.put(record, "resolution", "kept")
        )
        |> Repo.update!()
        |> result("detached", nil)

      {"copy", false} ->
        copy = String.slice(row.uid, 0, 36) <> "-ket"
        rec = Map.merge(record, %{"resolution" => "copied", "original_uid" => row.uid})
        row = row |> Ecto.Changeset.change(uid: copy) |> Repo.update!()
        push(inst, row, json, hash, folder, %{state: "drifted", drift: rec})

      _ ->
        push(inst, row, json, hash, folder, %{drift: Map.put(record, "resolution", "overwritten")})
    end
  end

  # Grafana resolves a save by title within the folder: the `copy` policy's `<uid>-ket` needs its own title, or it
  # takes over (overwrite) or is refused next to the user's edited dashboard
  defp copy_title(json, uid) do
    if String.ends_with?(uid, "-ket"),
      do: Map.update(json, "title", "Ket", &(&1 <> " (Ket)")),
      else: json
  end

  defp push(inst, row, json, hash, folder, extra) do
    body = %{
      "dashboard" =>
        json
        |> Map.put("uid", row.uid)
        |> copy_title(row.uid)
        |> Map.delete("id")
        |> Generate.canonical(),
      "folderUid" => folder,
      "overwrite" => true,
      "message" => "Updated by Ket"
    }

    now = DateTime.utc_now()

    case Kind.api(inst, "POST", "/api/dashboards/db", body) do
      {:ok, s, %{"version" => v} = res} when s in 200..299 ->
        row
        |> Ecto.Changeset.change(
          Map.merge(
            %{
              state: "synced",
              last_pushed_hash: hash,
              last_pushed_version: v,
              last_pushed_at: now,
              grafana_version: v,
              checked_at: now,
              folder_uid: folder,
              url: res["url"],
              last_error: nil
            },
            extra
          )
        )
        |> Repo.update!()
        |> result(if(extra[:state] == "drifted", do: "copied", else: "pushed"), nil)

      {:ok, s, body} ->
        failed(row, message(s, body), now)

      {:error, msg} ->
        failed(row, msg, now)
    end
  end

  defp checked(row, version, now, extra \\ []) do
    row
    |> Ecto.Changeset.change(
      [grafana_version: version, checked_at: now, last_error: nil] ++ extra
    )
    |> Repo.update!()
  end

  defp failed(row, msg, now) do
    row
    |> Ecto.Changeset.change(
      state: "error",
      last_error: String.slice(msg, 0, 500),
      checked_at: now
    )
    |> Repo.update!()
    |> result("error", msg)
  end

  defp result(row, action, error),
    do: %{id: row.id, key: row.key, uid: row.uid, state: row.state, action: action, error: error}

  @doc false
  # the changed paths between Ket's JSON and Grafana's copy (volatile keys ignored), at most 50
  def changes(ours, theirs) do
    a = flatten(Generate.canonical(Map.drop(as_map(ours), @volatile)), "")
    b = flatten(Generate.canonical(Map.drop(as_map(theirs), @volatile)), "")

    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reject(&(Map.get(a, &1) == Map.get(b, &1)))
    |> Enum.take(@max_changes)
    |> Enum.map(&%{"path" => &1, "ket" => Map.get(a, &1), "grafana" => Map.get(b, &1)})
  end

  defp as_map(%Jason.OrderedObject{values: v}), do: Map.new(v)
  defp as_map(m) when is_map(m), do: m

  defp flatten(%Jason.OrderedObject{values: v}, prefix),
    do: v |> Enum.flat_map(fn {k, x} -> flatten(x, join(prefix, k)) end) |> Map.new()

  defp flatten(l, prefix) when is_list(l),
    do:
      l
      |> Enum.with_index()
      |> Enum.flat_map(fn {x, i} -> flatten(x, "#{prefix}[#{i}]") end)
      |> Map.new()

  defp flatten(v, prefix), do: %{prefix => v}

  defp join("", k), do: k
  defp join(p, k), do: p <> "." <> k

  defp ensure_folder(inst) do
    title = inst.config["folder"] || "Ket"
    uid = folder_uid(title)

    case Kind.api(inst, "GET", "/api/folders/" <> uid, nil) do
      {:ok, 200, _} ->
        {:ok, uid}

      {:ok, 404, _} ->
        case Kind.api(inst, "POST", "/api/folders", %{"uid" => uid, "title" => title}) do
          {:ok, s, _} when s in 200..299 ->
            {:ok, uid}

          {:ok, s, body} ->
            {:error, Error.new(:unavailable, "Grafana folder: " <> message(s, body))}

          {:error, msg} ->
            {:error, Error.new(:unavailable, "Grafana folder: " <> msg)}
        end

      {:ok, s, body} ->
        {:error, Error.new(:unavailable, "Grafana folder: " <> message(s, body))}

      {:error, msg} ->
        {:error, Error.new(:unavailable, "Grafana: " <> msg)}
    end
  end

  @doc "The folder uid of a folder title: its slug (`Ket` → `ket`), or a hash when the title has no slug."
  @spec folder_uid(String.t()) :: String.t()
  def folder_uid(title) do
    slug =
      title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)

    if slug == "",
      do:
        "ket-" <>
          (:sha256 |> :crypto.hash(title) |> Base.encode16(case: :lower) |> binary_part(0, 12)),
      else: slug
  end

  defp message(s, %{"message" => m}) when is_binary(m),
    do: "HTTP #{s}: #{String.slice(m, 0, 300)}"

  defp message(s, _body), do: "HTTP #{s}"

  defp rows(int_id, env_id),
    do:
      Repo.all(
        from(d in Dashboard,
          where: d.integration_id == ^int_id and d.env_id == ^env_id,
          order_by: [asc: d.key]
        )
      )

  @doc """
  The generation context of install `inst` in `env` (`Ket.Grafana.Generate.ctx/0`): links to the env's pages
  under `KET_PUBLIC_URL`, the runtimes in use (`opts[:runtimes]`, else the `runtime` label values of the KRM
  series of the last day), the live push settings and whether the env has Railway or Cloudflare monitors
  (`opts[:railway]`, 27 §8.4, and `opts[:cloudflare]`, 28 §15.4: their dashboards).
  """
  @spec context(map(), map(), keyword()) :: map()
  def context(inst, env, opts \\ []) do
    %{
      env_id: env.id,
      links: links(env),
      runtimes: Keyword.get_lazy(opts, :runtimes, fn -> runtimes(env.id) end),
      railway: Keyword.get_lazy(opts, :railway, fn -> platform?(env.id, "railway") end),
      cloudflare: Keyword.get_lazy(opts, :cloudflare, fn -> platform?(env.id, "cloudflare") end),
      live:
        if(inst.config["live_push"] == true,
          do: %{stream: Generate.stream(env.id), metrics: live_metrics(inst)}
        )
    }
  end

  @doc "The KRM metric names an install pushes to Grafana Live (`live_metrics`, default CPU, memory and network)."
  @spec live_metrics(map()) :: [String.t()]
  def live_metrics(inst) do
    case inst.config["live_metrics"] do
      [_ | _] = l -> l
      _ -> ["system.cpu.utilization", "system.memory.utilization", "system.network.io"]
    end
  end

  defp platform?(env_id, platform) do
    Repo.exists?(
      from m in Ket.Krm.Monitor,
        where: m.env_id == ^env_id and m.platform == ^platform and m.state != "retired"
    )
  end

  defp runtimes(env_id) do
    now = System.os_time(:millisecond)
    window = %{from: now - 86_400_000, to: now}

    case PromQL.label_values(
           env_id,
           "runtime",
           [~s({job="krm", runtime=~".+"})],
           window,
           []
         ) do
      {:ok, values} ->
        values |> Enum.map(&Generate.runtime/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

      _ ->
        []
    end
  rescue
    e ->
      Logger.debug("grafana: runtimes of #{env_id} unknown: #{Exception.message(e)}")
      []
  catch
    :exit, _ -> []
  end

  defp links(env) do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      base when is_binary(base) ->
        with %{} = p <- Tenancy.get_project(env.project_id),
             %{} = org <- Tenancy.get_org(p.org_id) do
          root = "#{String.trim_trailing(base, "/")}/#{org.slug}/#{p.slug}/#{env.slug}"

          %{
            "nodes" => root <> "/nodes",
            "traces" => root <> "/traces",
            "logs" => root <> "/logs",
            "ai" => root <> "/ai",
            "scripts" => root <> "/scripts"
          }
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # --- data sources -------------------------------------------------------------------------------------------------

  @doc """
  Creates or updates the env's Ket Prometheus, Loki and Tempo data sources in the install's Grafana with a new
  read key, then revokes the previous one. `{:ok, %{datasources: [%{uid, name, type, action}], key_id, url}}`.
  """
  @spec provision_datasources(map(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def provision_datasources(inst, env, author) do
    with {:ok, base} <- ket_url(inst),
         %{} = project <-
           Tenancy.get_project(env.project_id) || {:error, Error.new(:not_found, "project")},
         {:ok, token, key} <- mint(inst, env, project, author) do
      inst |> put_all(datasources(base, env, project, token)) |> provisioned(inst, env, key, base)
    end
  end

  defp provisioned({:ok, done}, inst, env, key, base) do
    previous = remember_key(inst.id, env.id, key.id)
    if previous && previous != key.id, do: Keys.revoke(previous)
    {:ok, %{datasources: done, key_id: key.id, url: "#{base}/obs/v1/e/#{env.id}"}}
  end

  defp provisioned({:error, e}, _inst, _env, key, _base) do
    Keys.revoke(key.id)
    {:error, e}
  end

  defp ket_url(inst) do
    url =
      inst.config["ket_url"] || Keyword.get(Application.get_env(:ket, :boot, []), :public_url) ||
        "http://localhost:8080"

    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, String.trim_trailing(url, "/")}

      _ ->
        invalid("ket_url must be an http(s) URL")
    end
  end

  defp mint(inst, env, project, author) do
    case Keys.issue(%{
           kind: :sat,
           org_id: project.org_id,
           name: "grafana #{inst.name} #{env.slug}",
           description: "Grafana data sources of the #{inst.name} install",
           grants: [%{"perm" => "analytics:read", "envs" => [env.id]}],
           surfaces: ["obs"],
           created_by: member(author)
         }) do
      {:ok, token, key} -> {:ok, token, key}
      {:error, _} -> {:error, Error.new(:internal, "could not mint the read key")}
    end
  end

  defp member("member:" <> id), do: id
  defp member(_author), do: nil

  # read-modify-write of the cursor under a row lock (Postgres) / immediate transaction (SQLite): concurrent
  # provisions of two envs keep both key ids; returns the env's previous key id
  defp remember_key(int_id, env_id, key_id) do
    {:ok, previous} =
      Repo.transact_write(fn ->
        i =
          if Repo.dialect() == :postgres,
            do: Repo.one!(from(i in Integration, where: i.id == ^int_id, lock: "FOR UPDATE")),
            else: Repo.get!(Integration, int_id)

        cursor = i.cursor || %{}
        keys = cursor["grafana_keys"] || %{}
        cursor = Map.put(cursor, "grafana_keys", Map.put(keys, env_id, key_id))
        i |> Ecto.Changeset.change(cursor: cursor) |> Repo.update!()
        {:ok, keys[env_id]}
      end)

    previous
  end

  @doc false
  # the data source bodies of Grafana's data source API (the file snippet's settings, `Ket.Obs.Snippets`)
  def datasources(base, env, project, token) do
    u = Generate.ds_uids(env.id)
    root = "#{base}/obs/v1/e/#{env.id}"
    suffix = " #{project.slug}/#{env.slug}"
    secure = %{"httpHeaderValue1" => "Bearer " <> token}

    [
      %{
        "uid" => u.prom,
        "name" => "Ket Prometheus" <> suffix,
        "type" => "prometheus",
        "access" => "proxy",
        "url" => root <> "/prometheus",
        "jsonData" => %{
          "httpMethod" => "POST",
          "prometheusType" => "Prometheus",
          "prometheusVersion" => "2.53.0",
          "httpHeaderName1" => "Authorization"
        },
        "secureJsonData" => secure
      },
      %{
        "uid" => u.loki,
        "name" => "Ket Loki" <> suffix,
        "type" => "loki",
        "access" => "proxy",
        "url" => root <> "/loki",
        "jsonData" => %{
          "httpHeaderName1" => "Authorization",
          "maxLines" => 1000,
          "derivedFields" => [
            %{
              "name" => "TraceID",
              "matcherType" => "label",
              "matcherRegex" => "trace_id",
              "datasourceUid" => u.tempo,
              "url" => "${__value.raw}"
            }
          ]
        },
        "secureJsonData" => secure
      },
      %{
        "uid" => u.tempo,
        "name" => "Ket Tempo" <> suffix,
        "type" => "tempo",
        "access" => "proxy",
        "url" => root <> "/tempo",
        "jsonData" => %{
          "httpHeaderName1" => "Authorization",
          "nodeGraph" => %{"enabled" => false},
          "tracesToLogsV2" => %{
            "datasourceUid" => u.loki,
            "filterByTraceID" => true,
            "spanStartTimeShift" => "-5m",
            "spanEndTimeShift" => "5m"
          },
          "tracesToMetrics" => %{"datasourceUid" => u.prom},
          "serviceMap" => %{"datasourceUid" => u.prom}
        },
        "secureJsonData" => secure
      }
    ]
  end

  defp put_all(inst, bodies) do
    Enum.reduce_while(bodies, {:ok, []}, fn body, {:ok, acc} ->
      case put_ds(inst, body) do
        {:ok, action} ->
          {:cont,
           {:ok,
            acc ++ [%{uid: body["uid"], name: body["name"], type: body["type"], action: action}]}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp put_ds(inst, body) do
    path = "/api/datasources/uid/" <> body["uid"]

    case Kind.api(inst, "GET", path, nil) do
      {:ok, 200, _} -> write_ds(inst, "PUT", path, body, "updated")
      {:ok, 404, _} -> write_ds(inst, "POST", "/api/datasources", body, "created")
      {:ok, s, b} -> {:error, Error.new(:unavailable, "Grafana data source: " <> message(s, b))}
      {:error, msg} -> {:error, Error.new(:unavailable, "Grafana: " <> msg)}
    end
  end

  defp write_ds(inst, method, path, body, action) do
    case Kind.api(inst, method, path, body) do
      {:ok, s, _} when s in 200..299 -> {:ok, action}
      {:ok, s, b} -> {:error, Error.new(:unavailable, "Grafana data source: " <> message(s, b))}
      {:error, msg} -> {:error, Error.new(:unavailable, "Grafana: " <> msg)}
    end
  end

  # --- live push ----------------------------------------------------------------------------------------------------

  @doc """
  The Grafana Live push targets (`Ket.Grafana.LivePush`): every enabled `grafana` install with `dashboard_sink`
  and `live_push` on, resolved for each env it has generated dashboards in, as `%{env_id => [install]}`.
  """
  @spec live_targets() :: %{String.t() => [map()]}
  def live_targets do
    installs =
      from(i in Integration, where: i.kind == "grafana" and i.enabled and is_nil(i.deleted_at))
      |> Repo.all()
      |> Enum.filter(&("dashboard_sink" in (&1.provides || [])))
      |> Map.new(&{&1.id, &1})

    pairs =
      if installs == %{},
        do: [],
        else:
          Repo.all(
            from(d in Dashboard,
              where: d.integration_id in ^Map.keys(installs),
              group_by: [d.integration_id, d.env_id],
              select: {d.integration_id, d.env_id}
            )
          )

    for {int_id, env_id} <- pairs,
        {:ok, inst} <- [Integrations.resolved(installs[int_id], env_id)],
        inst.config["live_push"] == true,
        reduce: %{} do
      acc -> Map.update(acc, env_id, [inst], &[inst | &1])
    end
  end

  # --- the job ------------------------------------------------------------------------------------------------------

  @doc """
  The hourly sync of every attached generated dashboard (`Ket.Grafana.Sync`): per install and env, the install
  resolved for that env (a disabled one is skipped). Returns the number of dashboards checked.
  """
  @spec sync_all() :: non_neg_integer()
  def sync_all do
    pairs =
      Repo.all(
        from(d in Dashboard,
          where: d.state != "detached",
          group_by: [d.integration_id, d.env_id],
          select: {d.integration_id, d.env_id}
        )
      )

    pairs
    |> Enum.map(fn {int_id, env_id} -> sync_pair(int_id, env_id) end)
    |> Enum.sum()
  end

  defp sync_pair(int_id, env_id) do
    with %Integration{deleted_at: nil, enabled: true} = i <- Repo.get(Integration, int_id),
         %{} = env <- Tenancy.get_environment(env_id),
         {:ok, inst} <- Integrations.resolved(i, env_id),
         {:ok, results} <- sync(inst, env) do
      length(results)
    else
      {:error, %Error{message: m}} ->
        Logger.warning("grafana sync of #{int_id} in #{env_id} failed: #{m}")
        0

      _ ->
        0
    end
  rescue
    e ->
      Logger.warning("grafana sync of #{int_id} in #{env_id} failed: #{Exception.message(e)}")
      0
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
