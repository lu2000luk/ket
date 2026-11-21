defmodule Ket.Cohorts do
  @moduledoc """
  Cohorts (02 §10.6): project-level definitions in the app DB (`Ket.Cohorts.Cohort`, rules in
  `Ket.Cohorts.Definition`), materialized per environment into ClickHouse `cohort_members`, which the query layer's
  `cohort` filter reads (`Ket.Query.Filter`: `ket_canon(user_id) IN (SELECT user_id FROM cohort_members FINAL ...)`).

  Materialization of one cohort in one env (`materialize/3`), with `version` = a microsecond clock above the last:

    1. `INSERT INTO cohort_members SELECT` the members with the new version (`is_deleted = 0`);
    2. a tombstone (`is_deleted = 1`, new version) for every live member of an older version: those who left;
    3. count the members; `cohort_materializations` gets version, size and time.

  `ReplacingMergeTree(version, is_deleted)` keeps the latest row per user, so readers see the previous version until
  step 1 lands, and the new one after step 2. A run that fails before step 1 writes leaves the previous version as
  it was; the error goes to `last_error`, the version stays.
  shortcut: a run failing between steps 1 and 2 (or mid-insert) leaves old and new members readable together until the
  next run, which tombstones every older or stray row; make the swap atomic if that window matters.

  Runs: `Ket.Cohorts.Jobs.Materialize` every 15 minutes per env (all cohorts, nested ones first), and for one cohort
  in every env of its project on create, update, delete and `cohorts.materialize`. Queue `cohorts` runs one job at a
  time per `jobs` node (02 §10.6). A deleted cohort is tombstoned in every env; a cohort another live cohort
  references cannot be deleted.

  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, `:now`, else `config :ket, Ket.Cohorts, ch:, database:,
  canon_fn:` (tests), else `Ket.CH.Batch` (writes) / `Ket.CH.Read` (reads) and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Query, Ket.Repo, Ket.Tenancy, Ket.Types.JSON],
    exports: []

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Cohorts.{Cohort, Definition, State}
  alias Ket.Cohorts.Jobs.Materialize
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Query.{Ctx, Executor}

  @max_depth 3
  @max_members_page 1000

  @doc "This context's `Ket.Jobs` contribution: queue `cohorts` (one run at a time) and the 15-minute refresh."
  def jobs, do: [queues: [cohorts: 1], crontab: [Materialize.cron()]]

  # ---- definitions ----

  @doc "Creates a cohort of the project and queues its materialization in every env."
  @spec create(String.t(), map) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def create(project_id, attrs) do
    kind = attrs[:kind] || :dynamic

    with {:ok, definition} <- Definition.check(kind, attrs[:definition]),
         :ok <- check_refs(project_id, nil, definition),
         {:ok, c} <-
           %Cohort{project_id: project_id}
           |> Cohort.changeset(Map.merge(attrs, %{kind: kind, definition: definition}))
           |> Repo.insert()
           |> result() do
      enqueue(c)
      {:ok, c}
    end
  end

  @doc "Updates name, description or definition (the kind is fixed) and queues a materialization."
  @spec update(String.t(), String.t(), map) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    with {:ok, c} <- get(project_id, id),
         {:ok, attrs} <- checked_definition(c, Map.delete(attrs, :kind)),
         {:ok, c} <- c |> Cohort.changeset(attrs) |> Repo.update() |> result() do
      enqueue(c)
      {:ok, c}
    end
  end

  defp checked_definition(c, %{definition: d} = attrs) when not is_nil(d) do
    with {:ok, d} <- Definition.check(c.kind, d),
         :ok <- check_refs(c.project_id, c.id, d),
         do: {:ok, %{attrs | definition: d}}
  end

  defp checked_definition(_c, attrs), do: {:ok, Map.delete(attrs, :definition)}

  @doc "Soft-deletes a cohort no live cohort references; its members are tombstoned in every env."
  @spec delete(String.t(), String.t()) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def delete(project_id, id) do
    with {:ok, c} <- get(project_id, id),
         :ok <- unreferenced(c),
         {:ok, c} <-
           c |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result() do
      enqueue(c)
      {:ok, c}
    end
  end

  @spec get(String.t(), String.t()) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def get(project_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Cohort.__schema__(:type, :id), id),
         %Cohort{} = c <- Repo.one(from c in live(project_id), where: c.id == ^id) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "cohort not found")}
    end
  end

  @spec list(String.t()) :: [Cohort.t()]
  def list(project_id), do: Repo.all(from c in live(project_id), order_by: [c.inserted_at, c.id])

  @doc "The cohort's materializations, one per env that ran it."
  @spec states(String.t()) :: [State.t()]
  def states(cohort_id),
    do: Repo.all(from s in State, where: s.cohort_id == ^cohort_id, order_by: s.env_id)

  defp live(project_id),
    do: from(c in Cohort, where: c.project_id == ^project_id and is_nil(c.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # nested cohorts: live, same project, no cycle, depth <= 3 for every cohort of the project after the change
  defp check_refs(project_id, id, definition) do
    graph =
      project_id
      |> list()
      |> Map.new(&{&1.id, Definition.refs(&1.definition)})
      |> Map.put(id || :new, Definition.refs(definition))

    cond do
      Enum.any?(Definition.refs(definition), &(not Map.has_key?(graph, &1) or &1 == id)) ->
        {:error, Error.new(:invalid_input, "a cohort rule references an unknown cohort")}

      Enum.any?(Map.keys(graph), &too_deep?(graph, &1, 0)) ->
        {:error,
         Error.new(:invalid_input, "cohorts nest at most #{@max_depth} deep, without cycles")}

      true ->
        :ok
    end
  end

  # a cycle is infinitely deep, so this also refuses cycles
  defp too_deep?(_graph, _id, d) when d > @max_depth, do: true

  defp too_deep?(graph, id, d),
    do: Enum.any?(Map.get(graph, id, []), &too_deep?(graph, &1, d + 1))

  defp unreferenced(c) do
    if Enum.any?(list(c.project_id), &(c.id in Definition.refs(&1.definition))),
      do: {:error, Error.new(:conflict, "another cohort references this cohort")},
      else: :ok
  end

  @doc "Queues the materialization of `c` in `env_ids` (default every env of its project), in the caller's transaction."
  @spec enqueue(Cohort.t(), [String.t()] | :all) :: :ok
  def enqueue(%Cohort{} = c, env_ids \\ :all) do
    env_ids =
      if env_ids == :all,
        do: Enum.map(Tenancy.list_environments(c.project_id), & &1.id),
        else: env_ids

    for env_id <- env_ids,
        do: {:ok, _} = Oban.insert(Materialize.new(%{env_id: env_id, cohort_id: c.id}))

    :ok
  end

  # ---- materialization ----

  @doc "Queues one env-wide run for every env of every project with a live cohort (the 15-minute cron)."
  @spec enqueue_all() :: :ok
  def enqueue_all do
    projects =
      Repo.all(
        from c in Cohort, where: is_nil(c.deleted_at), distinct: true, select: c.project_id
      )

    for p <- projects,
        env <- Tenancy.list_environments(p),
        do: {:ok, _} = Oban.insert(Materialize.new(%{env_id: env.id}))

    :ok
  end

  @doc """
  Materializes every live cohort of the env's project, nested ones first; a failing cohort does not stop the rest.
  Returns the ids of the cohorts that failed.
  """
  @spec materialize_env(String.t(), keyword) :: :ok | {:error, [String.t()]}
  def materialize_env(env_id, opts \\ []) do
    case Tenancy.get_environment(env_id) do
      nil ->
        :ok

      env ->
        cohorts = list(env.project_id)
        graph = Map.new(cohorts, &{&1.id, Definition.refs(&1.definition)})

        cohorts
        |> Enum.sort_by(&level(graph, &1.id))
        |> Enum.reject(&match?({:ok, _}, materialize(env_id, &1, opts)))
        |> case do
          [] -> :ok
          failed -> {:error, Enum.map(failed, & &1.id)}
        end
    end
  end

  defp level(graph, id),
    do: graph |> Map.get(id, []) |> Enum.map(&(level(graph, &1) + 1)) |> Enum.max(fn -> 0 end)

  @doc """
  Materializes one cohort (a `%Cohort{}` or an id, deleted ones included) in one env. A deleted cohort is
  tombstoned and its state row removed.
  """
  @spec materialize(String.t(), Cohort.t() | String.t(), keyword) ::
          {:ok, State.t() | :deleted} | {:error, Error.t()}
  def materialize(env_id, cohort, opts \\ [])

  def materialize(env_id, id, opts) when is_binary(id) do
    case Repo.get(Cohort, id) do
      nil -> {:error, Error.new(:not_found, "cohort not found")}
      c -> materialize(env_id, c, opts)
    end
  end

  def materialize(env_id, %Cohort{deleted_at: nil} = c, opts) do
    prev = Repo.get_by(State, env_id: env_id, cohort_id: c.id)
    version = max(System.os_time(:microsecond), ((prev && prev.version) || 0) + 1)

    with {:ok, ch} <- ch(env_id, c, :write, opts),
         :ok <- insert_members(c, ch, version),
         :ok <- tombstone(ch, version),
         {:ok, size} <- size(ch) do
      record(env_id, c.id, version: version, size: size, materialized_at: now(), last_error: nil)
    else
      {:error, e} ->
        Logger.warning("cohort #{c.id} in #{env_id}: materialization failed (#{e.code})")
        record(env_id, c.id, last_error: "#{e.code}: #{e.message}")
        {:error, e}
    end
  end

  def materialize(env_id, %Cohort{} = c, opts) do
    with {:ok, ch} <- ch(env_id, c, :write, opts),
         :ok <- tombstone(ch, System.os_time(:microsecond)) do
      Repo.delete_all(from s in State, where: s.env_id == ^env_id and s.cohort_id == ^c.id)
      {:ok, :deleted}
    end
  end

  defp insert_members(%Cohort{kind: :dynamic} = c, ch, version) do
    {select, params} = Definition.select_sql(c.definition, ch.ctx)

    sql = """
    INSERT INTO #{ch.ctx.database}.cohort_members (env_id, cohort_id, user_id, version, is_deleted)
    SELECT {env:UUID}, {coh:UUID}, user_id, {ver:UInt64}, 0 FROM (#{select})
    """

    run(ch, sql, Map.merge(params, %{"coh" => ch.cohort, "ver" => version}))
  end

  # the ids travel in the body (`input()`), so no size limit of URL params applies; the interpolated values are
  # a validated env UUID, our cohort UUID and an integer
  defp insert_members(%Cohort{kind: :static, definition: d}, ch, version) do
    kind = if d["id_type"] == "distinct_id", do: :anonymous, else: :app_user
    env = Ket.ID.encode("env", Ecto.UUID.dump!(ch.ctx.env_id))

    rows =
      for id <- d["ids"] do
        {:ok, bin} = env |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode("usr")
        [bin]
      end

    sql = """
    INSERT INTO #{ch.ctx.database}.cohort_members (env_id, cohort_id, user_id, version, is_deleted)
    SELECT toUUID('#{ch.ctx.env_id}'), toUUID('#{ch.cohort}'), #{ch.ctx.canon_fn}(u), #{version}, 0
    FROM input('u UUID') FORMAT RowBinary
    """

    # no trailing newline: ClickHouse would read it as the first byte of the data
    data = Ch.RowBinary.encode_rows(rows, ["UUID"])
    with {:ok, _} <- query(ch, String.trim_trailing(sql), data, encode: false), do: :ok
  end

  defp tombstone(ch, version) do
    sql = """
    INSERT INTO #{ch.ctx.database}.cohort_members (env_id, cohort_id, user_id, version, is_deleted)
    SELECT env_id, cohort_id, user_id, {ver:UInt64}, 1 FROM #{ch.ctx.database}.cohort_members FINAL
    WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND version < {ver:UInt64}
    """

    run(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "ver" => version})
  end

  defp size(ch) do
    sql = """
    SELECT count() FROM #{ch.ctx.database}.cohort_members FINAL
    WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0
    """

    with {:ok, %{rows: [[n]]}} <-
           query(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort}, []),
         do: {:ok, n}
  end

  defp run(ch, sql, params) do
    with {:ok, _} <- query(ch, sql, params, []), do: :ok
  end

  defp query(ch, sql, params, opts) do
    case Ch.query(ch.conn, sql, params, [timeout: 610_000] ++ opts) do
      {:ok, _} = ok -> ok
      {:error, %Ch.Error{code: code}} -> {:error, Executor.map_error(code)}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp record(env_id, cohort_id, fields) do
    row =
      Map.merge(
        %{env_id: env_id, cohort_id: cohort_id, version: 0, size: 0, attempted_at: now()},
        Map.new(fields)
      )

    replace = [:attempted_at | Keyword.keys(fields)]

    Repo.insert_all(State, [row],
      on_conflict: {:replace, replace},
      conflict_target: [:env_id, :cohort_id]
    )

    {:ok, Repo.get_by!(State, env_id: env_id, cohort_id: cohort_id)}
  end

  defp now, do: DateTime.utc_now()

  # ---- members ----

  @doc """
  One page of an env's cohort members (canonical `usr_` ids, ascending), after the `usr_` id `after`.
  `opts`: `:limit` (1..1000, default 100), `:after`, plus the ClickHouse options.
  """
  @spec members(String.t(), Cohort.t(), keyword) ::
          {:ok, %{members: [String.t()], next: String.t() | nil}} | {:error, Error.t()}
  def members(env_id, %Cohort{} = c, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> min(@max_members_page) |> max(1)

    with {:ok, ch} <- ch(env_id, c, :read, opts),
         {:ok, after_uuid} <- after_uuid(opts[:after]),
         {:ok, %{rows: rows}} <-
           query(
             ch,
             """
             SELECT toString(user_id) FROM #{ch.ctx.database}.cohort_members FINAL
             WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND user_id > {after:UUID}
             ORDER BY user_id LIMIT {n:UInt64}
             """,
             %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "after" => after_uuid, "n" => limit},
             []
           ) do
      ids = for [u] <- rows, do: Ket.ID.encode("usr", Ecto.UUID.dump!(u))
      {:ok, %{members: ids, next: if(length(ids) == limit, do: List.last(ids))}}
    end
  end

  @doc """
  Whether `user_id` (`usr_`) is a member of cohort `ref` (a `coh_` id or the cohort's name) in `env_id`: one
  `cohort_members` point read (the bridge op `users.in_cohort`, 03 §5.4). `opts` as `members/3`.
  shortcut: matches the stored (canonical) id only; a pre-merge id reads as not a member until it is resolved (#27).
  """
  @spec member?(String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, boolean()} | {:error, Error.t()}
  def member?(env_id, project_id, ref, user_id, opts \\ []) do
    with {:ok, c} <- by_ref(project_id, ref),
         {:ok, user} <- user_uuid(user_id),
         {:ok, ch} <- ch(env_id, c, :read, opts),
         {:ok, %{rows: [[n]]}} <-
           query(
             ch,
             """
             SELECT count() FROM #{ch.ctx.database}.cohort_members FINAL
             WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND user_id = {u:UUID} AND is_deleted = 0
             """,
             %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "u" => user},
             []
           ) do
      {:ok, n > 0}
    end
  end

  defp by_ref(project_id, "coh_" <> _ = id), do: get(project_id, id)

  defp by_ref(project_id, name) when is_binary(name) do
    case Repo.one(from c in live(project_id), where: c.name == ^name, limit: 1) do
      nil -> {:error, Error.new(:not_found, "cohort not found")}
      c -> {:ok, c}
    end
  end

  defp user_uuid(id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"), {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_input, "user must be a usr_ id")}
    end
  end

  defp after_uuid(nil), do: {:ok, "00000000-0000-0000-0000-000000000000"}

  defp after_uuid(id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"),
         {:ok, u} <- Ecto.UUID.load(bin) do
      {:ok, u}
    else
      _ -> {:error, Error.new(:invalid_input, "after must be a usr_ id")}
    end
  end

  # ---- ClickHouse settings ----

  defp ch(env_id, c, mode, opts) do
    cfg = Application.get_env(:ket, __MODULE__, [])
    pool = if mode == :read, do: Ket.CH.Read, else: Ket.CH.Batch

    with {:ok, ctx} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn] || "ket_canon",
             now: opts[:now]
           ) do
      {:ok, bin} = Ket.ID.decode(c.id, "coh")
      {:ok, cohort} = Ecto.UUID.load(bin)
      {:ok, %{conn: opts[:conn] || cfg[:ch] || pool, ctx: ctx, cohort: cohort}}
    end
  end

  # the database `Ket.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
