defmodule Ket.Behavior do
  @moduledoc """
  Behavior spaces and user behavior vectors (02 §9.6, R-16). A space (`bsp_`, project level, `Ket.Behavior.Space`)
  is a checked definition (`Ket.Behavior.Definition`: features, window, transform, optional PCA and clusters);
  each env computes it into model versions (`Ket.Behavior.Model`) and per-user vectors in ClickHouse
  `user_behavior_vectors` (`Ket.Behavior.Compute`), which policies (05 §8.6), the user Ops and `ket_sql` read.

  Runs (`compute/3`, queue `rollups`, `Ket.Behavior.Jobs.Compute`), one per (env, space) at a time in the cluster:

    * **full** (nightly, and on create, definition change and `behavior_spaces.recompute`): a new model version
      when there is none, the definition changed (its hash), the current one is older than 7 days or
      `new_model: true`; else the current model (frozen normalization, so deltas stay comparable). A new model
      runs the statistics pass, then fits PCA (`Ket.Behavior.Kernels.pca/4`) and k-means (`kmeans/4`) on a sample of
      up to `sample` users (and at most 10M values), then writes every user's vector;
    * **incremental** (hourly): users with an event received since the previous run (5 min overlap, at most 24 h
      back) get a new vector with the state's model; nothing without one.

  The window ends at the start of tomorrow (UTC): `[today + 1 − window_days, today + 1)`, `window_end` is its
  exclusive end. A full run deletes the rows it did not rewrite (users who left the window, merged ids); readers
  compare `model_version` with the state's (`current`), which a full run sets only after its write succeeds, and
  incremental runs score with that model.

  Model artifacts are inlined into the model's `stats` (the caps keep them under about 1 MB), not `Ket.Storage`.
  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, else `config :ket, Ket.Behavior, ch:, read:, database:,
  canon_fn:` (tests), else `:batch` (runs) / `:read` (reads) and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Error,
      Ket.ID,
      Ket.Native,
      Ket.Query,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [Compute, Definition, Kernels, Model]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Behavior.{Compute, Definition, Kernels, Model, Space, State}
  alias Ket.Behavior.Jobs.Compute, as: Job
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Query.Ctx

  @model_days 7
  @max_values 10_000_000
  @top 8
  @max_page 1000

  @doc "This context's `Ket.Jobs` contribution: queue `rollups` and the nightly full and hourly incremental runs."
  def jobs, do: [queues: [rollups: 2], crontab: Job.cron()]

  # ---- spaces ----

  @doc "Creates a space of the project and queues its first full run in every env."
  @spec create(String.t(), map) :: {:ok, Space.t()} | {:error, Error.t()}
  def create(project_id, attrs) do
    with {:ok, d} <- Definition.check(attrs[:definition]),
         {:ok, s} <-
           %Space{project_id: project_id}
           |> Space.changeset(Map.put(attrs, :definition, d))
           |> Repo.insert()
           |> result() do
      enqueue(s)
      {:ok, s}
    end
  end

  @doc "Updates name, description or definition (the key is fixed); a changed definition queues a full run."
  @spec update(String.t(), String.t(), map) :: {:ok, Space.t()} | {:error, Error.t()}
  def update(project_id, ref, attrs) do
    with {:ok, s} <- get(project_id, ref),
         {:ok, attrs} <- checked(attrs),
         {:ok, s2} <- s |> Space.changeset(Map.delete(attrs, :key)) |> Repo.update() |> result() do
      if s2.definition != s.definition, do: enqueue(s2)
      {:ok, s2}
    end
  end

  defp checked(%{definition: d} = attrs) when not is_nil(d) do
    with {:ok, d} <- Definition.check(d), do: {:ok, %{attrs | definition: d}}
  end

  defp checked(attrs), do: {:ok, Map.delete(attrs, :definition)}

  @doc "Soft-deletes a space; its vectors are removed from every env in the background."
  @spec delete(String.t(), String.t()) :: {:ok, Space.t()} | {:error, Error.t()}
  def delete(project_id, ref) do
    with {:ok, s} <- get(project_id, ref),
         {:ok, s} <-
           s |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result() do
      enqueue(s)
      {:ok, s}
    end
  end

  @doc "A live space by `bsp_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, Space.t()} | {:error, Error.t()}
  def get(project_id, "bsp_" <> _ = id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Space.__schema__(:type, :id), id),
         %Space{} = s <- Repo.one(from s in live(project_id), where: s.id == ^id) do
      {:ok, s}
    else
      _ -> not_found()
    end
  end

  def get(project_id, key) when is_binary(key) do
    case Repo.one(from s in live(project_id), where: s.key == ^key) do
      nil -> not_found()
      s -> {:ok, s}
    end
  end

  def get(_project_id, _), do: not_found()

  defp not_found, do: {:error, Error.new(:not_found, "behavior space not found")}

  @spec list(String.t()) :: [Space.t()]
  def list(project_id), do: Repo.all(from s in live(project_id), order_by: [s.inserted_at, s.id])

  @doc "One page of `list/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(project_id, opts),
    do:
      Repo.Page.query(live(project_id), [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])

  defp live(project_id),
    do: from(s in Space, where: s.project_id == ^project_id and is_nil(s.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # ---- runs ----

  @doc """
  Queues a run of `s` in `env_ids` (default every env of its project), in the caller's transaction. `opts`:
  `mode` (`"full"` default, `"incremental"`), `new_model` (bool).
  """
  @spec enqueue(Space.t(), [String.t()] | :all, keyword) :: :ok
  def enqueue(%Space{} = s, env_ids \\ :all, opts \\ []) do
    env_ids =
      if env_ids == :all,
        do: Enum.map(Tenancy.list_environments(s.project_id), & &1.id),
        else: env_ids

    for env_id <- env_ids do
      args = %{
        env_id: env_id,
        space_id: s.id,
        mode: Keyword.get(opts, :mode, "full"),
        new_model: Keyword.get(opts, :new_model, false)
      }

      {:ok, _} = Oban.insert(Job.new(args))
    end

    :ok
  end

  @doc "Queues one run per env of every live space (the crons)."
  @spec enqueue_all(String.t()) :: :ok
  def enqueue_all(mode) do
    for s <- Repo.all(from s in Space, where: is_nil(s.deleted_at)),
        do: enqueue(s, :all, mode: mode)

    :ok
  end

  @doc """
  Runs one space (`%Space{}` or id, deleted ones included: their vectors are purged) in one env. `opts`: `mode`
  (`:full` default | `:incremental`), `new_model`, `today` (a `Date`, UTC), `since` (unix ms, incremental), the
  ClickHouse options. Returns the state, or `:busy` without waiting when another run of the space in the env holds
  its lock.
  """
  @spec compute(String.t(), Space.t() | String.t(), keyword) ::
          {:ok, State.t() | :deleted | :skipped | :busy} | {:error, Error.t()}
  def compute(env_id, space, opts \\ [])

  def compute(env_id, id, opts) when is_binary(id) do
    case Repo.get(Space, id) do
      nil -> not_found()
      s -> compute(env_id, s, opts)
    end
  end

  def compute(env_id, %Space{} = s, opts) do
    # no retries: a run already holding the lock returns :busy instead of pinning a queue slot while it waits
    fun = fn ->
      s = if s.deleted_at, do: s, else: Repo.get(Space, s.id) || s
      run(env_id, s, opts)
    end

    case :global.trans({{__MODULE__, env_id, s.id}, self()}, fun, [node() | Node.list()], 0) do
      :aborted -> {:ok, :busy}
      res -> res
    end
  end

  defp run(env_id, %Space{deleted_at: nil} = s, opts) do
    started = DateTime.utc_now()
    mode = Keyword.get(opts, :mode, :full)

    with {:ok, ctx} <- ctx(env_id, :write, opts) do
      res =
        case mode do
          :full -> full(ctx, s, started, opts)
          :incremental -> incremental(ctx, s, started, opts)
        end

      case res do
        {:ok, _} = ok ->
          ok

        {:error, e} ->
          Logger.warning("behavior space #{s.id} in #{env_id}: #{mode} run failed (#{e.code})")
          record(env_id, s.id, last_mode: to_string(mode), last_error: "#{e.code}: #{e.message}")
          {:error, e}
      end
    end
  end

  defp run(env_id, %Space{} = s, opts) do
    with {:ok, ctx} <- ctx(env_id, :write, opts),
         :ok <- Compute.purge(ctx, uuid(s.id, "bsp")) do
      Repo.delete_all(from st in State, where: st.env_id == ^env_id and st.space_id == ^s.id)
      {:ok, :deleted}
    end
  end

  defp full(ctx, s, started, opts) do
    w = window(s.definition, opts, nil)
    current = current_model(s.id, ctx.env)

    model =
      if new_model?(current, s, started, opts),
        do: new_model(ctx, s, w, current, started),
        else: {:ok, current}

    case model do
      {:ok, nil} ->
        empty_window(ctx, s, current, started)

      {:ok, m} ->
        with {:ok, n} <- write(ctx, s, m, w) do
          record(ctx.env, s.id,
            model_version: m.model_version,
            users: n,
            last_full_at: started,
            last_mode: "full",
            last_error: nil
          )
        end

      error ->
        error
    end
  end

  # no user in the window: the previous model (if any) stays current and its vectors are all stale
  defp empty_window(ctx, s, current, started) do
    with :ok <- if(current, do: Compute.purge(ctx, uuid(s.id, "bsp")), else: :ok) do
      record(ctx.env, s.id,
        model_version: (current && current.model_version) || 0,
        users: 0,
        last_full_at: started,
        last_mode: "full",
        last_error: nil
      )
    end
  end

  defp new_model?(nil, _s, _now, _opts), do: true

  defp new_model?(m, s, now, opts) do
    opts[:new_model] == true or m.stats["definition_hash"] != Definition.hash(s.definition) or
      DateTime.diff(now, m.computed_at) >= @model_days * 86_400
  end

  # rescores with the state's model: a model whose full write failed is not current yet
  defp incremental(ctx, s, started, opts) do
    prev = Repo.get_by(State, env_id: ctx.env, space_id: s.id)

    with %State{model_version: mv} when mv > 0 <- prev,
         %Model{} = m <- model(s.id, ctx.env, mv),
         w = window(m.stats["definition"], opts, since(prev, started, opts)),
         {:ok, n} <- write(ctx, s, m, w) do
      record(ctx.env, s.id,
        incremental_users: n,
        last_incremental_at: started,
        last_mode: "incremental",
        last_error: nil
      )
    else
      {:error, _} = error -> error
      _ -> {:ok, :skipped}
    end
  end

  defp since(prev, now, opts) do
    now_ms = DateTime.to_unix(now, :millisecond)

    cond do
      is_integer(opts[:since]) ->
        opts[:since]

      prev && (prev.last_incremental_at || prev.last_full_at) ->
        last = DateTime.to_unix(prev.last_incremental_at || prev.last_full_at, :millisecond)
        max(last - 300_000, now_ms - 86_400_000)

      true ->
        now_ms - 3_900_000
    end
  end

  defp window(d, opts, since) do
    stop = Date.add(opts[:today] || Date.utc_today(), 1)
    %{start: Date.add(stop, -d["window_days"]), end: stop, since: since}
  end

  defp write(ctx, s, m, w),
    do:
      Compute.insert(m.stats, ch(ctx), w, %{
        space: uuid(s.id, "bsp"),
        model_version: m.model_version
      })

  # statistics pass, fit sample, PCA and k-means; nil when the window has no user
  defp new_model(ctx, s, w, current, now) do
    case Compute.stats(s.definition, ch(ctx), w) do
      {:ok, %{"n" => 0}} -> {:ok, nil}
      {:ok, norm} -> fit_model(ctx, s, w, norm, current, now)
      error -> error
    end
  end

  defp fit_model(ctx, s, w, norm, current, now) do
    d = s.definition

    stats =
      Map.merge(norm, %{
        "definition" => d,
        "definition_hash" => Definition.hash(d),
        "feature_names" => Definition.names(d),
        "scale" => elem(Compute.layout(d), 1),
        "window_end" => Date.to_iso8601(w.end)
      })

    with {:ok, stats} <- fit(ctx, d, stats, w) do
      %Model{
        space_id: s.id,
        env_id: ctx.env,
        model_version: ((current && current.model_version) || 0) + 1,
        stats: stats,
        users: norm["n"],
        computed_at: now
      }
      |> Repo.insert()
      |> result()
    end
  end

  defp fit(ctx, d, stats, w) do
    names = stats["feature_names"]
    dims = length(names)
    pca? = d["reduce"]["kind"] == "pca"
    k = d["clusters"]
    stats = Map.put(stats, "dim_names", names)

    if not pca? and k == 0 do
      {:ok, Map.merge(stats, %{"pca" => nil, "clusters" => nil, "sample_users" => 0})}
    else
      limit = min(d["sample"], div(@max_values, dims))
      kopts = [seed: d["seed"]]

      with {:ok, x, n} <- Compute.sample(stats, ch(ctx), w, limit),
           {:ok, stats, y, out} <- pca(stats, d, x, dims, n, kopts),
           {:ok, stats} <- clusters(stats, y, out, min(k, n), kopts) do
        {:ok, Map.put(stats, "sample_users", n)}
      end
    end
  end

  defp pca(_stats, %{"reduce" => %{"kind" => "pca"}}, _x, _dims, n, _kopts) when n < 2,
    do: {:error, Error.new(:invalid_input, "PCA needs at least 2 users in the window")}

  defp pca(stats, %{"reduce" => %{"kind" => "pca", "dims" => k}}, x, dims, _n, kopts) do
    with {:ok, p} <- Kernels.pca(x, dims, k, kopts),
         {:ok, y} <- Kernels.project(x, dims, p, kopts) do
      pca = %{
        "dims" => k,
        "mean" => Kernels.unpack(p.mean),
        "components" => Enum.chunk_every(Kernels.unpack(p.components), dims),
        "eigenvalues" => Kernels.unpack(p.eigenvalues),
        "explained" => Kernels.unpack(p.explained),
        "converged" => Enum.all?(p.converged)
      }

      names = Enum.map(1..k, &"pc#{&1}")
      {:ok, Map.merge(stats, %{"pca" => pca, "dim_names" => names}), y, k}
    end
  end

  defp pca(stats, _d, x, dims, _n, _kopts), do: {:ok, Map.put(stats, "pca", nil), x, dims}

  defp clusters(stats, _y, _dims, 0, _kopts), do: {:ok, Map.put(stats, "clusters", nil)}

  defp clusters(stats, y, dims, k, kopts) do
    with {:ok, km} <- Kernels.kmeans(y, dims, k, kopts),
         {:ok, %{labels: labels}} <- Kernels.assign(y, dims, km.centroids, kopts) do
      counts = labels |> Kernels.unpack_labels() |> Enum.frequencies()

      {:ok,
       Map.put(stats, "clusters", %{
         "k" => k,
         "centroids" => Enum.chunk_every(Kernels.unpack(km.centroids), dims),
         "inertia" => km.inertia,
         "converged" => km.converged,
         "sizes" => for(i <- 0..(k - 1), do: Map.get(counts, i, 0))
       })}
    end
  end

  defp record(env_id, space_id, fields) do
    row =
      Map.merge(
        %{
          env_id: env_id,
          space_id: space_id,
          model_version: 0,
          users: 0,
          incremental_users: 0,
          attempted_at: DateTime.utc_now()
        },
        Map.new(fields)
      )

    Repo.insert_all(State, [row],
      on_conflict: {:replace, [:attempted_at | Keyword.keys(fields)]},
      conflict_target: [:space_id, :env_id]
    )

    {:ok, Repo.get_by!(State, env_id: env_id, space_id: space_id)}
  end

  # ---- reads ----

  @doc "The current (latest) model of a space in an env, or nil."
  @spec current_model(String.t(), String.t()) :: Model.t() | nil
  def current_model(space_id, env_id) do
    Repo.one(
      from m in Model,
        where: m.space_id == ^space_id and m.env_id == ^env_id,
        order_by: [desc: m.model_version],
        limit: 1
    )
  end

  @doc "One model version, or nil."
  @spec model(String.t(), String.t(), integer) :: Model.t() | nil
  def model(space_id, env_id, version),
    do: Repo.get_by(Model, space_id: space_id, env_id: env_id, model_version: version)

  @doc "One page of a space's model versions in an env, newest first (`Ket.Repo.Page`)."
  @spec models(String.t(), String.t(), keyword) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def models(env_id, space_id, opts) do
    q = from m in Model, where: m.space_id == ^space_id and m.env_id == ^env_id
    Repo.Page.query(q, [desc: :model_version], opts[:limit], opts[:after])
  end

  @doc "The space's state in the env (nil before its first run)."
  @spec state(String.t(), String.t()) :: State.t() | nil
  def state(env_id, space_id), do: Repo.get_by(State, env_id: env_id, space_id: space_id)

  @doc "Stored vectors of the space in the env (ClickHouse; nil when it cannot be read)."
  @spec vector_count(String.t(), Space.t(), keyword) :: non_neg_integer() | nil
  def vector_count(env_id, %Space{} = s, opts \\ []) do
    with {:ok, ctx} <- ctx(env_id, :read, opts),
         {:ok, %{rows: [[n]]}} <-
           Compute.query(
             ch(ctx),
             "SELECT count() FROM #{ctx.database}.user_behavior_vectors FINAL " <>
               "WHERE env_id = {env:UUID} AND space_id = {space:UUID}",
             %{"env" => ctx.env_id, "space" => uuid(s.id, "bsp")}
           ) do
      n
    else
      _ -> nil
    end
  end

  @doc """
  The clusters of a space's model in the env (#154; the current model, or `opts[:version]`): `%{model_version, k,
  inertia, converged, sample_users, clusters: [%{cluster, sample_users, share, vectors, centroid, top}]}`, nil
  when the model has no clusters. `cluster` is 1-based as in the vectors; `vectors` counts the stored vectors of
  that model version per cluster (ClickHouse; nil when it cannot be read or with `counts: false`); `centroid` is in the space's dims and
  `top` lists the #{@top} input features (`feature_names`) with the largest |value| of the centroid, projected back
  through the PCA when the space reduces (so a cluster reads as "evt:purchase +1.9, ses:active_days +1.2").
  """
  @spec clusters(String.t(), Space.t(), keyword) :: {:ok, map() | nil} | {:error, Error.t()}
  def clusters(env_id, %Space{} = s, opts \\ []) do
    m =
      if is_integer(opts[:version]),
        do: model(s.id, env_id, opts[:version]),
        else: current_model(s.id, env_id)

    case m do
      nil ->
        {:error, Error.new(:not_found, "the space has no model in this environment")}

      %Model{stats: %{"clusters" => nil}} ->
        {:ok, nil}

      %Model{stats: %{"clusters" => cl}} = m ->
        n = if opts[:counts] == false, do: nil, else: counts(env_id, s, m, opts)
        {:ok, describe_clusters(m, cl, n)}

      _ ->
        {:ok, nil}
    end
  end

  defp counts(env_id, s, m, opts) do
    with {:ok, ctx} <- ctx(env_id, :read, opts),
         {:ok, %{rows: rows}} <-
           Compute.query(
             ch(ctx),
             "SELECT cluster, count() FROM #{ctx.database}.user_behavior_vectors FINAL " <>
               "WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32} " <>
               "GROUP BY cluster",
             %{"env" => ctx.env_id, "space" => uuid(s.id, "bsp"), "mv" => m.model_version}
           ) do
      Map.new(rows, fn [c, n] -> {c, n} end)
    else
      _ -> nil
    end
  end

  defp describe_clusters(m, cl, counts) do
    st = m.stats
    sizes = cl["sizes"] || []
    total = Enum.sum(sizes)
    features = st["feature_names"] || []

    %{
      model_version: m.model_version,
      k: cl["k"],
      inertia: cl["inertia"],
      converged: cl["converged"],
      sample_users: total,
      clusters:
        for {{c, n}, j} <- Enum.with_index(Enum.zip(cl["centroids"] || [], sizes), 1) do
          back = back_project(c, st["pca"])

          %{
            cluster: j,
            sample_users: n,
            share: if(total > 0, do: n / total, else: 0.0),
            vectors: counts && Map.get(counts, j, 0),
            centroid: c,
            top:
              features
              |> Enum.zip(back)
              |> Enum.sort_by(fn {_, v} -> -abs(v) end)
              |> Enum.take(@top)
              |> Enum.map(fn {d, v} -> %{dim: d, value: v} end)
          }
        end
    }
  end

  # a centroid in PCA coordinates back in the normalized input dims: mean + Σ_i c_i · component_i
  defp back_project(c, nil), do: c

  defp back_project(c, %{"mean" => mean, "components" => comps}) do
    Enum.zip(c, comps)
    |> Enum.reduce(mean, fn {ci, comp}, acc -> Enum.zip_with(acc, comp, &(&1 + ci * &2)) end)
  end

  @doc """
  The user's vector in each live space of the env's project (or only `opts[:space]`, an id or key): `space_id`,
  `space_key`, `model_version`, `current` (the space's current model), `window_end`, `cluster`, `dims` (names),
  `vec` and `top` (the #{@top} largest |value| dims). `user_id` is a `usr_` id; merged ids resolve.
  """
  @spec vectors_of(String.t(), String.t(), keyword) :: {:ok, [map()]} | {:error, Error.t()}
  def vectors_of(env_id, user_id, opts \\ []) do
    with {:ok, env} <- env(env_id),
         {:ok, u} <- user_uuid(user_id),
         {:ok, spaces} <- spaces_for(env.project_id, opts[:space]),
         {:ok, ctx} <- ctx(env_id, :read, opts),
         do: read_vectors(ctx, u, spaces)
  end

  defp read_vectors(_ctx, _u, []), do: {:ok, []}

  defp read_vectors(ctx, u, spaces) do
    by_uuid = Map.new(spaces, &{uuid(&1.id, "bsp"), &1})

    sql = """
    SELECT toString(space_id), model_version, window_end, vec, cluster
    FROM #{ctx.database}.user_behavior_vectors FINAL
    WHERE env_id = {env:UUID} AND user_id = #{ctx.canon_fn}({u:UUID}) AND space_id IN {spaces:Array(UUID)}
    ORDER BY space_id
    """

    params = %{"env" => ctx.env_id, "u" => u, "spaces" => Map.keys(by_uuid)}

    with {:ok, %{rows: rows}} <- Compute.query(ch(ctx), sql, params) do
      {:ok, Enum.map(rows, &render_row(&1, by_uuid, ctx.env))}
    end
  end

  defp render_row([sp, mv, we, vec, c], by_uuid, env_id),
    do: render_vector(by_uuid[sp], env_id, mv, we, vec, c)

  defp spaces_for(project_id, nil), do: {:ok, list(project_id)}

  defp spaces_for(project_id, ref) do
    with {:ok, s} <- get(project_id, ref), do: {:ok, [s]}
  end

  defp render_vector(s, env_id, mv, window_end, vec, cluster) do
    current = state(env_id, s.id)
    m = model(s.id, env_id, mv)
    names = (m && m.stats["dim_names"]) || []

    named =
      if length(names) == length(vec), do: names, else: Enum.map(1..length(vec)//1, &"d#{&1}")

    top =
      named
      |> Enum.zip(vec)
      |> Enum.sort_by(fn {_, v} -> -abs(v) end)
      |> Enum.take(@top)
      |> Enum.map(fn {d, v} -> %{dim: d, value: v} end)

    %{
      space_id: s.id,
      space_key: s.key,
      model_version: mv,
      current: current != nil and current.model_version == mv,
      window_end: window_end,
      cluster: cluster,
      dims: named,
      vec: vec,
      top: top
    }
  end

  @doc """
  One page of a space's vectors in the env, by canonical user id: `%{vectors: [%{user_id, model_version,
  window_end, cluster, vec}], next}`. `opts`: `limit` (1..#{@max_page}, default 100), `after` (`usr_` id),
  `cluster` (only that cluster), plus the ClickHouse options.
  """
  @spec vectors(String.t(), Space.t(), keyword) :: {:ok, map()} | {:error, Error.t()}
  def vectors(env_id, %Space{} = s, opts \\ []) do
    limit = opts |> Keyword.get(:limit) |> Kernel.||(100) |> min(@max_page) |> max(1)

    with {:ok, ctx} <- ctx(env_id, :read, opts),
         {:ok, after_u} <- after_uuid(opts[:after]) do
      cluster = if is_integer(opts[:cluster]), do: " AND cluster = {cluster:UInt16}", else: ""

      sql = """
      SELECT toString(user_id), model_version, window_end, cluster, vec
      FROM #{ctx.database}.user_behavior_vectors FINAL
      WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND user_id > {after:UUID}#{cluster}
      ORDER BY user_id LIMIT {n:UInt64}
      """

      params = %{
        "env" => ctx.env_id,
        "space" => uuid(s.id, "bsp"),
        "after" => after_u,
        "n" => limit
      }

      params = if cluster == "", do: params, else: Map.put(params, "cluster", opts[:cluster])

      with {:ok, %{rows: rows}} <- Compute.query(ch(ctx), sql, params) do
        vs = Enum.map(rows, &vector_row/1)
        {:ok, %{vectors: vs, next: if(length(vs) == limit, do: List.last(vs).user_id)}}
      end
    end
  end

  defp vector_row([u, mv, we, c, vec]),
    do: %{
      user_id: Ket.ID.encode("usr", Ecto.UUID.dump!(u)),
      model_version: mv,
      window_end: we,
      cluster: c,
      vec: vec
    }

  # ---- helpers ----

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp user_uuid("usr_" <> _ = id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"),
         {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> bad_user()
    end
  end

  defp user_uuid(_), do: bad_user()

  defp bad_user, do: {:error, Error.new(:invalid_input, "user_id must be a usr_ id")}

  defp after_uuid(nil), do: {:ok, "00000000-0000-0000-0000-000000000000"}

  defp after_uuid(id) do
    case user_uuid(id) do
      {:ok, u} -> {:ok, u}
      _ -> {:error, Error.new(:invalid_input, "after must be a usr_ id")}
    end
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  defp ch(ctx), do: Map.take(ctx, [:conn, :database, :canon_fn, :env_id])

  defp ctx(env_id, mode, opts) do
    cfg = Application.get_env(:ket, __MODULE__, [])

    # Ctx validates the env id and both identifiers
    with {:ok, q} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn]
           ) do
      {:ok,
       %{
         conn: opts[:conn] || pool(mode, cfg),
         database: q.database,
         canon_fn: q.canon_fn,
         env_id: q.env_id,
         env: env_id
       }}
    end
  end

  defp pool(:read, cfg), do: cfg[:read] || cfg[:ch] || :read
  defp pool(_mode, cfg), do: cfg[:ch] || :batch

  # the database `Ket.Analytics.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
