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
  time per `jobs` node (02 §10.6). One cohort in one env is materialized by one process at a time across the
  cluster (a `:global` lock, waited for, so a run queued behind another still runs with the newest definition). A
  deleted cohort is tombstoned in every env; a cohort another live cohort references cannot be deleted.

  Every successful run appends `cohort_size_history` (kept 400 days), broadcasts the change for `member_of/3`'s
  cache (`Ket.Cohorts.Membership`), and a run for one cohort (save, `cohorts.materialize`) bumps the env's
  `config_version`, so cached insight results filtered on the cohort are recomputed. Edits bump it too.

  Membership diff (05 §12.4, #217): a dynamic cohort that is watched (`emit_events`, or a script handles
  `cohorts.entered:<key>` / `cohorts.left:<key>`, the key being the cohort's `key` or else its `coh_` id) and was
  materialized before gets its entered and left members computed before each run writes. After the run they become
  `$cohort_entered` / `$cohort_exited` events (`$cohort`, `$cohort_key`, `$cohort_name`; with `emit_events`; through
  server ingest on an edge node, a deterministic uuid per cohort, version, user and kind, so at most one per user
  per refresh) and the always-durable hooks (one trigger per user). Emission failures are logged; the run stays.
  shortcut: events need a distinct id, so a member without an app user id (anonymous only) gets the hooks but no
  event; add a user -> distinct id lookup if anonymous journeys need them.
  shortcut: the diff runs the member SELECT once more just before the insert, so a user whose rules flip within
  those seconds can get an event for a membership the run did not write (or miss one); diff the written versions
  when ClickHouse is the only backend.

  Lifecycle (05 §12.4, `Ket.Cohorts.Lifecycle`): the cron creates the seven `$` cohorts in every project
  (`ensure_lifecycle/1`) and every env-wide run writes the `$lifecycle` user property of the users whose segment
  changed (`user_properties`, version = now in ms, like a `$set`), unsetting it for users in none.

  Beyond 02 §10.6 (as the mature products do): `duplicate/3`, CSV upload (`import_csv/2`, `Ket.Cohorts.CSV`),
  "save as cohort" from an insight (`create_from_insight/4`, `Ket.Cohorts.Actors`), `size_history/3`, and
  `export/3` (members with user properties, JSON or CSV pages).

  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, `:now`, else `config :ket, Ket.Cohorts, ch:, database:,
  canon_fn:` (tests), else `:batch` (writes) / `:read` (reads) and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Cluster,
      Ket.Error,
      Ket.Groups,
      Ket.ID,
      Ket.Query,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: []

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Cohorts.{Actors, Cohort, CSV, Definition, Lifecycle, Membership, SizePoint, State}
  alias Ket.Cohorts.Jobs.Materialize
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Query.{Ctx, Executor}

  @max_depth 3
  @max_members_page 1000
  @max_export_page 10_000
  @max_export_props 20
  @history_days 400
  @member_cols ~w(env_id cohort_id user_id version is_deleted)
  @prop_cols ~w(env_id user_id key value value_type version is_deleted ts source_uuid)
  @emit_batch 500
  # users per direction one run fans out to (events + hook jobs); the rest is logged and skipped
  @diff_cap 100_000

  @doc false
  # every node: the `member_of/3` cache, after Ket.PubSub
  def child_spec(_), do: Membership.child_spec(nil)

  @doc "This context's `Ket.Jobs` contribution: queue `cohorts` (one run at a time) and the 15-minute refresh."
  def jobs, do: [queues: [cohorts: 1], crontab: [Materialize.cron()]]

  # ---- definitions ----

  @doc "Creates a cohort of the project and queues its materialization in every env."
  @spec create(String.t(), map) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def create(project_id, attrs) do
    kind = attrs[:kind] || :dynamic

    serialize(project_id)

    with {:ok, definition} <- Definition.check(kind, attrs[:definition]),
         :ok <- key_free(project_id, nil, attrs[:key]),
         :ok <- check_refs(project_id, nil, definition),
         :ok <- check_insight(project_id, definition),
         {:ok, c} <-
           %Cohort{project_id: project_id}
           |> Cohort.changeset(Map.merge(attrs, %{kind: kind, definition: definition}))
           |> Repo.insert()
           |> result() do
      enqueue(c)
      bump(c.project_id)
      {:ok, c}
    end
  end

  @doc "Updates name, description or definition (the kind is fixed) and queues a materialization."
  @spec update(String.t(), String.t(), map) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    serialize(project_id)

    with {:ok, c} <- get(project_id, id),
         :ok <- key_free(project_id, c.id, attrs[:key]),
         {:ok, attrs} <- checked_definition(c, Map.delete(attrs, :kind)),
         {:ok, c} <- c |> Cohort.changeset(attrs) |> Repo.update() |> result() do
      enqueue(c)
      bump(c.project_id)
      {:ok, c}
    end
  end

  defp checked_definition(c, %{definition: d} = attrs) when not is_nil(d) do
    with {:ok, d} <- Definition.check(c.kind, d),
         :ok <- check_refs(c.project_id, c.id, d),
         :ok <- check_insight(c.project_id, d),
         do: {:ok, %{attrs | definition: d}}
  end

  defp checked_definition(_c, attrs), do: {:ok, Map.delete(attrs, :definition)}

  @doc "Soft-deletes a cohort no live cohort references; its members are tombstoned in every env."
  @spec delete(String.t(), String.t()) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def delete(project_id, id) do
    serialize(project_id)

    with {:ok, c} <- get(project_id, id),
         :ok <- not_builtin(c),
         :ok <- unreferenced(c),
         {:ok, c} <-
           c |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result() do
      enqueue(c)
      bump(c.project_id)
      # `member_of/3` reads live cohorts only: drop cached answers that still hold this one
      Enum.each(Tenancy.list_environments(project_id), &Membership.changed(&1.id))
      {:ok, c}
    end
  end

  # cached insight results key on config_version (02 §10.8): a cohort edit invalidates them in every env
  defp bump(project_id),
    do: Enum.each(Tenancy.list_environments(project_id), &Tenancy.bump_config_version(&1.id))

  @doc "Copies a cohort (definition, kind, description) under `attrs[:name]` (default `<name> (copy)`)."
  @spec duplicate(String.t(), String.t(), map) :: {:ok, Cohort.t()} | {:error, Error.t()}
  def duplicate(project_id, id, attrs \\ %{}) do
    with {:ok, c} <- get(project_id, id) do
      create(project_id, %{
        name: attrs[:name] || String.slice("#{c.name} (copy)", 0, 200),
        description: Map.get(attrs, :description, c.description),
        kind: c.kind,
        definition: c.definition
      })
    end
  end

  @doc """
  CSV upload (`Ket.Cohorts.CSV`): a new static cohort (`attrs` `name`, `description`) or, with `attrs[:id]`, the
  ids of an existing static id-list cohort replaced (`mode: "replace"`, default) or extended (`"append"`, same
  `id_type`). `attrs`: `csv`, `id_type` (default `app_user_id`), `column`, `delimiter`. Returns the cohort and the
  parse report (`accepted`, `duplicates`, `rejected_count`, `rejected`).
  """
  @spec import_csv(String.t(), map) :: {:ok, Cohort.t(), map} | {:error, Error.t()}
  def import_csv(project_id, attrs) do
    id_type = attrs[:id_type] || "app_user_id"

    with {:ok, report} <-
           CSV.parse(attrs[:csv] || "",
             id_type: id_type,
             column: attrs[:column],
             delimiter: attrs[:delimiter] || ","
           ),
         :ok <- if(report.ids == [], do: bad("the CSV holds no valid id"), else: :ok),
         {:ok, c} <- csv_target(project_id, attrs, id_type, report.ids) do
      {:ok, c, Map.delete(report, :ids)}
    end
  end

  defp csv_target(project_id, %{id: id} = attrs, id_type, ids) when is_binary(id) do
    with {:ok, c} <- get(project_id, id) do
      case {c.kind, c.definition, attrs[:mode] || "replace"} do
        {:static, %{"ids" => _}, "replace"} ->
          update(project_id, id, %{definition: %{id_type: id_type, ids: ids}})

        {:static, %{"ids" => old, "id_type" => ^id_type}, "append"} ->
          update(project_id, id, %{definition: %{id_type: id_type, ids: old ++ ids}})

        {:static, %{"ids" => _}, "append"} ->
          bad("append needs the cohort's own id_type")

        _ ->
          bad("CSV upload replaces the ids of a static id-list cohort only")
      end
    end
  end

  defp csv_target(project_id, attrs, id_type, ids) do
    create(project_id, %{
      name: attrs[:name],
      description: attrs[:description],
      kind: :static,
      definition: %{id_type: id_type, ids: ids}
    })
  end

  @doc """
  "Save as cohort": a static cohort of the actors of one point of an insight run in `env_id`
  (`Ket.Cohorts.Actors`). `attrs`: `name`, `description`, `query` (insight AST), `select`; `ctx_opts`: the
  `Ket.Query.prepare/2` context of that env (`timezone`, `group_types`, `now`, ...), checked here.
  """
  @spec create_from_insight(String.t(), String.t(), map, keyword) ::
          {:ok, Cohort.t()} | {:error, Error.t()}
  def create_from_insight(project_id, env_id, attrs, ctx_opts) do
    now = ctx_opts[:now] || DateTime.utc_now()

    with {:ok, %{env_id: env}} <- Ctx.new(env_id: env_id),
         {:ok, _} <-
           Actors.select_sql(
             attrs[:query],
             attrs[:select],
             [env_id: env, now: now] ++ Keyword.drop(ctx_opts, [:env_id, :now])
           ) do
      create(project_id, %{
        name: attrs[:name],
        description: attrs[:description],
        kind: :static,
        definition: %{
          insight: %{
            env_id: env,
            query: attrs[:query],
            select: attrs[:select],
            now: DateTime.to_unix(now, :millisecond)
          }
        }
      })
    end
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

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

  @doc """
  One page of `list/1` and the count of matches (`Ket.Repo.Page.counted/4`): `opts` `limit`, `after`, `q` (name or
  description), `kind` ("dynamic" or "static").
  """
  @spec page(String.t(), keyword()) ::
          {:ok, {[Cohort.t()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(project_id, opts) do
    q = live(project_id)
    q = if k = opts[:kind], do: from(c in q, where: c.kind == ^k), else: q

    q
    |> Repo.Page.search([:name, :description], opts[:q])
    |> Repo.Page.counted([asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The cohort's materializations, one per env that ran it."
  @spec states(String.t()) :: [State.t()]
  def states(cohort_id),
    do: Repo.all(from s in State, where: s.cohort_id == ^cohort_id, order_by: s.env_id)

  @doc """
  DSR (06 §5.6.2 `ch:cohorts`): the live static id-list cohorts of the project whose `ids` hold any of `ids` (app
  user, anonymous or `usr_` ids), as `%{id, name, matched}`.
  """
  @spec static_with(String.t(), [String.t()]) :: [map()]
  def static_with(project_id, ids) do
    wanted = MapSet.new(ids)

    for %Cohort{kind: :static, definition: %{"ids" => list}} = c <- list(project_id),
        matched = Enum.filter(list, &MapSet.member?(wanted, &1)),
        matched != [],
        do: %{id: c.id, name: c.name, matched: matched}
  end

  @doc """
  DSR erasure: removes `ids` from every static id-list cohort of the project (the list may become empty) and
  re-materializes the changed ones. Returns the ids removed.
  """
  @spec erase_ids(String.t(), [String.t()]) :: non_neg_integer()
  def erase_ids(project_id, ids) do
    serialize(project_id)
    wanted = MapSet.new(ids)

    for %Cohort{kind: :static, definition: %{"ids" => list} = d} = c <- list(project_id),
        {gone, kept} = Enum.split_with(list, &MapSet.member?(wanted, &1)),
        gone != [],
        reduce: 0 do
      n ->
        # no Definition.check: an empty list is allowed here, the cohort just has no members left
        {:ok, c} = c |> Cohort.changeset(%{definition: %{d | "ids" => kept}}) |> Repo.update()
        enqueue(c)
        n + length(gone)
    end
    |> tap(&if(&1 > 0, do: bump(project_id)))
  end

  defp live(project_id),
    do: from(c in Cohort, where: c.project_id == ^project_id and is_nil(c.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # check_refs/unreferenced read the project's cohorts, then write: one edit per project at a time, so two
  # concurrent edits cannot each pass against the other's old rules and commit a cycle. Write Ops run in a
  # transaction; on SQLite `Repo.transact_write/2` (IMMEDIATE) already serializes writers.
  defp serialize(project_id) do
    if Repo.dialect() == :postgres,
      do:
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["ket.cohorts:" <> project_id])

    :ok
  end

  # a stored "save as cohort" definition (also via create, update, duplicate) must compile, in an env of the project
  defp check_insight(project_id, %{"insight" => i}) do
    {:ok, env} = Ecto.UUID.cast(i["env_id"])

    if Enum.any?(Tenancy.list_environments(project_id), &(env_uuid(&1.id) == env)) do
      with {:ok, _} <- Actors.select_sql(i["query"], i["select"], insight_opts(project_id, i)),
           do: :ok
    else
      bad("insight.env_id is not an environment of the project")
    end
  end

  defp check_insight(_project_id, _definition), do: :ok

  defp insight_opts(project_id, i) do
    prj = Tenancy.get_project(project_id)

    [
      env_id: i["env_id"],
      timezone: (prj && prj.timezone) || "UTC",
      group_types: Ket.Groups.type_indexes(project_id),
      now: DateTime.from_unix!(i["now"], :millisecond)
    ]
  end

  defp env_uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.load!(bin)
  end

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

  # under `serialize/1`; the partial unique index is the backstop
  defp key_free(_project_id, _id, nil), do: :ok

  defp key_free(project_id, id, key) do
    q = from c in live(project_id), where: c.key == ^key, select: c.id

    case Repo.all(q) -- [id] do
      [] ->
        :ok

      _ ->
        {:error,
         Error.new(:conflict, "another cohort of the project has the key #{inspect(key)}")}
    end
  end

  defp not_builtin(%Cohort{key: "$" <> _}),
    do: {:error, Error.new(:conflict, "a built-in lifecycle cohort cannot be deleted")}

  defp not_builtin(_), do: :ok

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

  @doc """
  Queues one env-wide run for every env of every project with a live cohort, or with a deleted one whose members
  are not tombstoned yet (the 15-minute cron).
  """
  @spec enqueue_all() :: :ok
  def enqueue_all do
    for org <- Tenancy.list_orgs(), p <- Tenancy.list_projects(org.id), do: ensure_lifecycle(p.id)

    projects =
      Repo.all(
        from c in Cohort,
          left_join: s in State,
          on: s.cohort_id == c.id,
          where: is_nil(c.deleted_at) or not is_nil(s.cohort_id),
          distinct: true,
          select: c.project_id
      )

    for p <- projects,
        env <- Tenancy.list_environments(p),
        do: {:ok, _} = Oban.insert(Materialize.new(%{env_id: env.id}))

    :ok
  end

  @doc """
  Creates the lifecycle cohorts (`Ket.Cohorts.Lifecycle`) the project lacks, without queueing runs: the env-wide
  runs materialize them.
  """
  @spec ensure_lifecycle(String.t()) :: :ok
  def ensure_lifecycle(project_id) do
    keys = Lifecycle.keys()
    have = Repo.all(from c in live(project_id), where: c.key in ^keys, select: c.key)

    for {key, name, definition} <- Lifecycle.segments(), key not in have do
      # a concurrent cron on another node may insert it first: the partial unique index keeps one
      Repo.insert(
        %Cohort{
          project_id: project_id,
          key: key,
          name: name,
          kind: :dynamic,
          definition: definition
        },
        on_conflict: :nothing
      )
    end

    :ok
  end

  @doc """
  Materializes every live cohort of the env's project, nested ones first, then tombstones the deleted cohorts that
  still have a state row in the env (their delete run failed); a failing cohort does not stop the rest. Returns the
  ids of the cohorts that failed.
  """
  @spec materialize_env(String.t(), keyword) :: :ok | {:error, [String.t()]}
  def materialize_env(env_id, opts \\ []) do
    case Tenancy.get_environment(env_id) do
      nil ->
        :ok

      env ->
        cohorts = list(env.project_id)
        graph = Map.new(cohorts, &{&1.id, Definition.refs(&1.definition)})

        deleted =
          Repo.all(
            from c in Cohort,
              join: s in State,
              on: s.cohort_id == c.id and s.env_id == ^env_id,
              where: c.project_id == ^env.project_id and not is_nil(c.deleted_at),
              order_by: c.id
          )

        failed =
          cohorts
          |> Enum.sort_by(&level(graph, &1.id, 0))
          |> Kernel.++(deleted)
          |> Enum.reject(&match?({:ok, _}, materialize(env_id, &1, opts)))

        lifecycle_traits(env_id, cohorts, opts)

        if failed == [], do: :ok, else: {:error, Enum.map(failed, & &1.id)}
    end
  end

  # bounded: a cycle (which check_refs refuses) must not recurse forever
  defp level(_graph, _id, d) when d > @max_depth, do: 0

  defp level(graph, id, d),
    do:
      graph
      |> Map.get(id, [])
      |> Enum.map(&(level(graph, &1, d + 1) + 1))
      |> Enum.max(fn -> 0 end)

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

  def materialize(env_id, %Cohort{} = c, opts) do
    # one run per (env, cohort) in the cluster; the next one waits, then runs with what is stored by then
    {res, after_lock} =
      :global.trans({{__MODULE__, env_id, c.id}, self()}, fn -> locked(env_id, c, opts) end)

    # events and hook jobs go out after the lock is released, so the next run does not wait on the fan-out
    after_lock.()
    res
  end

  defp locked(env_id, c, opts) do
    c = if c.deleted_at, do: c, else: Repo.get(Cohort, c.id) || c
    {res, after_lock} = run_materialize(env_id, c, opts)

    if match?({:ok, _}, res) do
      Membership.changed(env_id)
      if opts[:bump], do: Tenancy.bump_config_version(env_id)
    end

    {res, after_lock}
  end

  defp run_materialize(env_id, %Cohort{deleted_at: nil} = c, opts) do
    prev = Repo.get_by(State, env_id: env_id, cohort_id: c.id)
    version = next_version(prev)

    with {:ok, ch} <- ch(env_id, c, :write, opts),
         {:ok, diff} <- diff(env_id, c, ch, prev),
         :ok <- insert_members(c, ch, version) do
      finish(env_id, c, ch, version, diff)
    else
      {:error, e} -> {failed(env_id, c, e), fn -> :ok end}
    end
  end

  # the state row stays until the tombstone lands, so the cron retries it (`materialize_env/2`)
  defp run_materialize(env_id, %Cohort{} = c, opts) do
    with {:ok, ch} <- ch(env_id, c, :write, opts),
         :ok <- tombstone(ch, next_version(Repo.get_by(State, env_id: env_id, cohort_id: c.id))) do
      Repo.delete_all(from s in State, where: s.env_id == ^env_id and s.cohort_id == ^c.id)
      {{:ok, :deleted}, fn -> :ok end}
    else
      {:error, e} ->
        Logger.warning("cohort #{c.id} in #{env_id}: tombstone failed (#{e.code})")
        record(env_id, c.id, last_error: "#{e.code}: #{e.message}")
        {{:error, e}, fn -> :ok end}
    end
  end

  defp finish(env_id, c, ch, version, diff) do
    with :ok <- tombstone(ch, version),
         {:ok, size} <- size(ch) do
      at = now()
      history(env_id, c.id, version, size, at)

      res =
        record(env_id, c.id, version: version, size: size, materialized_at: at, last_error: nil)

      {res, fn -> notify(env_id, c, ch, version, diff) end}
    else
      # the new members are written, so a retry no longer sees them enter: their entries go out now. Leavers are
      # not tombstoned yet and the retry reports them.
      {:error, e} ->
        {failed(env_id, c, e), fn -> notify(env_id, c, ch, version, entered(diff)) end}
    end
  end

  defp entered(nil), do: nil
  defp entered({entered, _left}), do: {entered, []}

  defp failed(env_id, c, e) do
    Logger.warning("cohort #{c.id} in #{env_id}: materialization failed (#{e.code})")
    record(env_id, c.id, last_error: "#{e.code}: #{e.message}")
    {:error, e}
  end

  # above the last version even when this node's clock is behind the one that wrote it
  defp next_version(prev),
    do: max(System.os_time(:microsecond), ((prev && prev.version) || 0) + 1)

  # ---- membership diff: $cohort_entered / $cohort_exited and the cohorts.entered/left hooks ----

  # no diff on a first run (everyone would "enter") or for an unwatched cohort
  defp diff(env_id, %Cohort{kind: :dynamic} = c, ch, %State{materialized_at: %DateTime{}}) do
    if c.emit_events or hooked?(env_id, c) do
      {select, params} = Definition.select_sql(c.definition, ch.ctx)
      params = Map.put(params, "coh", ch.cohort)

      old = """
      SELECT user_id FROM #{members(ch)}
      WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0
      """

      with {:ok, entered} <-
             ids(ch, c, "SELECT user_id FROM (#{select}) WHERE user_id NOT IN (#{old})", params),
           {:ok, left} <-
             ids(ch, c, "SELECT user_id FROM (#{old}) WHERE user_id NOT IN (#{select})", params),
           do: {:ok, {entered, left}}
    else
      {:ok, nil}
    end
  end

  defp diff(_env_id, _c, _ch, _prev), do: {:ok, nil}

  # capped (one row over the cap tells an overflow), so a huge swing cannot fill memory, ingest and Oban
  defp ids(ch, c, select, params) do
    cap = Application.get_env(:ket, __MODULE__, [])[:diff_cap] || @diff_cap

    with {:ok, %{rows: rows}} <-
           query(ch, "SELECT toString(user_id) FROM (#{select}) LIMIT #{cap + 1}", params, []) do
      if length(rows) > cap do
        Logger.warning(
          "cohort #{c.id} in #{ch.ctx.env_id}: more than #{cap} members moved, only #{cap} notified"
        )
      end

      {:ok, for([u] <- Enum.take(rows, cap), do: u)}
    end
  end

  defp hook_key(c), do: c.key || c.id

  defp hooked?(env_id, c) do
    for(
      f <- ~w(cohorts.entered cohorts.left),
      v <- ["", ".background"],
      do: "#{f}#{v}:#{hook_key(c)}"
    )
    |> Enum.any?(&(hooks().handlers(env_id, &1) != []))
  end

  defp notify(_env_id, _c, _ch, _version, nil), do: :ok
  defp notify(_env_id, _c, _ch, _version, {[], []}), do: :ok

  defp notify(env_id, c, ch, version, {entered, left}) do
    apps = app_ids(ch, entered ++ left)
    at = System.os_time(:millisecond)

    for {kind, hook, users} <- [
          {"$cohort_entered", "cohorts.entered", entered},
          {"$cohort_exited", "cohorts.left", left}
        ] do
      if c.emit_events, do: emit(env_id, c, version, kind, users, apps, at)
      run_hooks(env_id, c, version, hook, users, apps)
    end

    :ok
  end

  # canonical member -> its latest app user id (members without one are anonymous)
  defp app_ids(ch, users) do
    users |> Enum.chunk_every(1000) |> Enum.flat_map(&app_ids_page(ch, &1)) |> Map.new()
  end

  defp app_ids_page(ch, chunk) do
    sql = """
    SELECT toString(u), app FROM (
      SELECT #{ch.ctx.canon_fn}(user_id) AS u, #{Ket.Analytics.dialect().merge(:arg_max_if, "app_user_id")} AS app
      FROM #{ch.ctx.database}.users
      WHERE env_id = {env:UUID} AND #{ch.ctx.canon_fn}(user_id) IN {ids:Array(UUID)}
      GROUP BY u
    )
    """

    case query(ch, sql, %{"env" => ch.ctx.env_id, "ids" => chunk}, []) do
      {:ok, %{rows: rows}} -> for [u, a] <- rows, is_binary(a) and a != "", do: {u, a}
      {:error, _} -> []
    end
  end

  defp emit(env_id, c, version, kind, users, apps, at) do
    props =
      %{"$cohort" => c.id, "$cohort_key" => c.key, "$cohort_name" => c.name}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    users
    |> Enum.flat_map(fn u ->
      case apps do
        %{^u => app} ->
          [
            %{
              "event" => kind,
              "uuid" => event_uuid([kind, c.id, Integer.to_string(version), u]),
              "ts" => at,
              "app_user_id" => app,
              "properties" => props
            }
          ]

        _ ->
          []
      end
    end)
    |> Enum.chunk_every(@emit_batch)
    |> Enum.each(fn batch ->
      case emitter().(env_id, batch) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.warning("cohort #{c.id} in #{env_id}: #{kind} not emitted (#{inspect(e)})")
      end
    end)
  end

  # the same uuid on a retry of the same run, so ingest dedup keeps one event
  defp event_uuid(parts),
    do: :sha256 |> :crypto.hash(Enum.join(parts, "|")) |> binary_part(0, 16) |> Ecto.UUID.load!()

  # `enqueue` is `:none` without handlers (an ETS read), so an emit-only cohort costs nothing here
  defp run_hooks(env_id, c, version, family, users, apps) do
    hook = "#{family}:#{hook_key(c)}"
    Enum.each(users, &enqueue_hook(env_id, c, version, hook, &1, apps[&1]))
  end

  defp enqueue_hook(env_id, c, version, hook, u, app) do
    usr = Ket.ID.encode("usr", Ecto.UUID.dump!(u))

    ctx = fn ->
      %{
        user: %{id: usr, appId: app, anonymousId: nil, verified: true, props: %{}, counts: %{}},
        cohort: %{key: hook_key(c), id: c.id}
      }
    end

    case hooks().enqueue(env_id, hook, ctx, trigger_id: "#{c.id}:#{version}:#{usr}", user: usr) do
      {:error, e} -> Logger.warning("cohort #{c.id} in #{env_id}: #{hook} not queued (#{e.code})")
      _ -> :ok
    end
  end

  defp hooks, do: Application.get_env(:ket, __MODULE__, [])[:hooks] || Ket.Scripts.Dispatch

  defp emitter, do: Application.get_env(:ket, __MODULE__, [])[:emit] || (&append_events/2)

  @doc false
  # server ingest runs where the WAL is: an edge node (this one when it is one, or there is no cluster)
  @spec append_events(String.t(), [map]) :: {:ok, map} | {:error, term}
  def append_events(env_id, events) do
    target =
      case Ket.Cluster.members(:edge) do
        [] -> node()
        nodes -> if node() in nodes, do: node(), else: Enum.random(nodes)
      end

    :erpc.call(target, Ket.Ingest, :append_server, [env_id, events, [key_id: "cohorts"]], 60_000)
  catch
    kind, e -> {:error, {kind, e}}
  end

  # ---- the $lifecycle trait ----

  defp lifecycle_traits(env_id, cohorts, opts) do
    ranked =
      Lifecycle.segments()
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {{key, _, _}, i} ->
        case Enum.find(cohorts, &(&1.key == key)) do
          nil -> []
          c -> [{i, coh_uuid(c.id), Jason.encode!(Lifecycle.trait(key))}]
        end
      end)

    with [_ | _] <- ranked,
         {:ok, ch} <- conn_ctx(env_id, :write, opts),
         :ok <- write_traits(ch, ranked) do
      :ok
    else
      [] ->
        :ok

      {:error, e} ->
        Logger.warning("lifecycle traits in #{env_id} not written (#{e.code})")
        :ok
    end
  end

  defp write_traits(ch, ranked) do
    db = ch.ctx.database
    canon = ch.ctx.canon_fn
    d = Ket.Analytics.dialect()
    rank = Enum.map_join(ranked, " ", fn {i, _, _} -> "WHEN {c#{i}:UUID} THEN #{i}" end)
    value = Enum.map_join(ranked, " ", fn {i, _, _} -> "WHEN #{i} THEN {v#{i}:String}" end)

    seg = """
    SELECT user_id AS u, CASE min(r) #{value} END AS v FROM (
      SELECT user_id, CASE cohort_id #{rank} END AS r FROM #{d.final("#{db}.cohort_members")}
      WHERE env_id = {env:UUID} AND cohort_id IN {ids:Array(UUID)} AND is_deleted = 0
    ) GROUP BY user_id
    """

    current = """
    SELECT #{canon}(user_id) AS u, #{d.arg_max("value", "version", nil)} AS v, #{d.arg_max("is_deleted", "version", nil)} AS d
    FROM #{db}.user_properties WHERE env_id = {env:UUID} AND key = {k:String} GROUP BY u
    """

    params =
      Enum.reduce(ranked, %{}, fn {i, c, v}, acc ->
        Map.merge(acc, %{"c#{i}" => c, "v#{i}" => v})
      end)
      |> Map.merge(%{
        "env" => ch.ctx.env_id,
        "ids" => for({_, c, _} <- ranked, do: c),
        "k" => "$lifecycle",
        "ver" => System.os_time(:millisecond),
        "now" => System.os_time(:millisecond),
        "zero" => "00000000-0000-0000-0000-000000000000"
      })

    row = "{ver:UInt64}, %DEL, fromUnixTimestamp64Milli({now:Int64}), {zero:UUID}"

    set = """
    SELECT {env:UUID}, s.u, {k:String}, s.v, 'string', #{String.replace(row, "%DEL", "0")} FROM (#{seg}) AS s
    WHERE concat(toString(s.u), '|', s.v) NOT IN (
      SELECT concat(toString(u), '|', v) FROM (#{current}) WHERE d = 0
    )
    """

    unset = """
    SELECT {env:UUID}, o.u, {k:String}, 'null', 'null', #{String.replace(row, "%DEL", "1")} FROM (#{current}) AS o
    WHERE o.d = 0 AND o.u NOT IN (SELECT u FROM (#{seg}))
    """

    with :ok <- write_props(ch, set, params), do: write_props(ch, unset, params)
  end

  defp write_props(ch, select, params) do
    case Ket.Analytics.insert_select("#{ch.ctx.database}.user_properties", {select, params},
           columns: @prop_cols,
           conn: ch.conn,
           timeout: 610_000
         ) do
      :ok -> :ok
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, %Ket.Error{}} = e -> e
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp insert_members(%Cohort{kind: :dynamic} = c, ch, version) do
    {select, params} = Definition.select_sql(c.definition, ch.ctx)
    sql = "SELECT {env:UUID}, {coh:UUID}, user_id, {ver:UInt64}, 0 FROM (#{select})"
    write(ch, sql, Map.merge(params, %{"coh" => ch.cohort, "ver" => version}))
  end

  # save as cohort: the insight's actors, in the env it was run in only
  defp insert_members(%Cohort{kind: :static, definition: %{"insight" => i}} = c, ch, version) do
    cond do
      i["env_id"] != ch.ctx.env_id ->
        :ok

      frozen?(Ket.ID.encode("env", Ecto.UUID.dump!(ch.ctx.env_id)), c) ->
        carry_forward(ch, version)

      true ->
        insight_members(c, i, ch, version)
    end
  end

  # the ids travel in the body (`input()`), so no size limit of URL params applies; the interpolated values are
  # a validated env UUID, our cohort UUID and an integer
  defp insert_members(%Cohort{kind: :static, definition: d}, ch, version) do
    env = Ket.ID.encode("env", Ecto.UUID.dump!(ch.ctx.env_id))

    rows =
      for id <- d["ids"] do
        {:ok, bin} =
          case d["id_type"] do
            "user_id" -> Ket.ID.decode(id, "usr")
            "distinct_id" -> env |> Ket.ID.derive_user(:anonymous, id) |> Ket.ID.decode("usr")
            _ -> env |> Ket.ID.derive_user(:app_user, id) |> Ket.ID.decode("usr")
          end

        [bin]
      end

    if Ket.Analytics.capabilities().body_input,
      do: static_body(ch, rows, version),
      else: static_params(ch, rows, version)
  end

  defp static_body(ch, rows, version) do
    sql = """
    INSERT INTO #{ch.ctx.database}.cohort_members (#{Enum.join(@member_cols, ", ")})
    SELECT toUUID('#{ch.ctx.env_id}'), toUUID('#{ch.cohort}'), #{ch.ctx.canon_fn}(u), #{version}, 0
    FROM input('u UUID') FORMAT RowBinary
    """

    # no trailing newline: ClickHouse would read it as the first byte of the data
    data = Ket.Analytics.encode(rows, ["UUID"])
    with {:ok, _} <- query(ch, String.trim_trailing(sql), data, encode: false), do: :ok
  end

  # a backend without request-body input binds the ids as one array parameter (an embedded database has no URL)
  defp static_params(ch, rows, version) do
    ids = for [bin] <- rows, do: Ecto.UUID.cast!(bin)

    sql =
      "SELECT {env:UUID}, {coh:UUID}, #{ch.ctx.canon_fn}(u), {ver:UInt64}, 0 " <>
        "FROM (SELECT unnest({ids:Array(UUID)}) AS u)"

    write(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "ver" => version, "ids" => ids})
  end

  defp insight_members(c, i, ch, version) do
    ctx_opts =
      [env_id: ch.ctx.env_id, database: ch.ctx.database, canon_fn: ch.ctx.canon_fn] ++
        Keyword.delete(insight_opts(c.project_id, i), :env_id)

    with {:ok, {select, params}} <- Actors.select_sql(i["query"], i["select"], ctx_opts) do
      sql = "SELECT {env:UUID}, {coh:UUID}, user_id, {ver:UInt64}, 0 FROM (#{select})"
      write(ch, sql, Map.merge(params, %{"coh" => ch.cohort, "ver" => version}))
    end
  end

  # a saved insight is a snapshot: once materialized (and not edited since that run started), later runs keep its
  # members, canonicalized, instead of re-running the query over events that TTL or late data change
  # shortcut: "edited since" compares the app node's updated_at with the jobs node's version clock; skew between
  # them can skip one re-query after an edit, store a definition hash on the state if that matters
  defp frozen?(env_id, c) do
    case Repo.get_by(State, env_id: env_id, cohort_id: c.id) do
      %State{version: v} when is_integer(v) and v > 0 ->
        DateTime.to_unix(c.updated_at, :microsecond) < v

      _ ->
        false
    end
  end

  defp carry_forward(ch, version) do
    sql = """
    SELECT {env:UUID}, {coh:UUID}, #{ch.ctx.canon_fn}(user_id), {ver:UInt64}, 0 FROM (
      SELECT user_id FROM #{members(ch)}
      WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND version < {ver:UInt64}
    )
    """

    write(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "ver" => version})
  end

  defp tombstone(ch, version) do
    sql = """
    SELECT env_id, cohort_id, user_id, {ver:UInt64}, 1 FROM #{members(ch)}
    WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND version < {ver:UInt64}
    """

    write(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "ver" => version})
  end

  defp size(ch) do
    sql = """
    SELECT count() FROM #{members(ch)}
    WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0
    """

    with {:ok, %{rows: [[n]]}} <-
           query(ch, sql, %{"env" => ch.ctx.env_id, "coh" => ch.cohort}, []),
         do: {:ok, n}
  end

  # the latest version of each member row
  defp members(ch), do: Ket.Analytics.dialect().final("#{ch.ctx.database}.cohort_members")

  # `select` (rows in @member_cols order) into cohort_members: the backend's INSERT … SELECT
  defp write(ch, select, params) do
    table = "#{ch.ctx.database}.cohort_members"

    case Ket.Analytics.insert_select(table, {select, params},
           columns: @member_cols,
           conn: ch.conn,
           timeout: 610_000
         ) do
      :ok -> :ok
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, %Ket.Error{}} = e -> e
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp query(ch, sql, params, opts) do
    case Ket.Analytics.query({sql, params}, [conn: ch.conn] ++ [timeout: 610_000] ++ opts) do
      {:ok, _} = ok -> ok
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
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

  defp history(env_id, cohort_id, version, size, at) do
    Repo.insert_all(SizePoint, [
      %{env_id: env_id, cohort_id: cohort_id, version: version, size: size, materialized_at: at}
    ])

    cutoff = DateTime.add(at, -@history_days * 86_400)

    Repo.delete_all(
      from p in SizePoint,
        where: p.env_id == ^env_id and p.cohort_id == ^cohort_id and p.materialized_at < ^cutoff
    )
  end

  @doc "The cohort's size per successful materialization in the env, newest first (at most `limit`, 1..1000)."
  @spec size_history(String.t(), String.t(), pos_integer) :: [SizePoint.t()]
  def size_history(env_id, cohort_id, limit \\ 100) do
    Repo.all(
      from p in SizePoint,
        where: p.env_id == ^env_id and p.cohort_id == ^cohort_id,
        order_by: [desc: p.materialized_at, desc: p.version],
        limit: ^(limit |> min(1000) |> max(1))
    )
  end

  # ---- membership of one user ----

  @doc """
  The live cohorts (`coh_` ids, sorted) the user (`usr_` id or UUID; merged ids resolve to the canonical user) is
  a member of in the env, as of each cohort's latest materialization (`Ket.Cohorts.Membership` holds the
  consistency rules and the per-node cache). A failed ClickHouse read is no membership (and is not cached).
  `opts`: the ClickHouse options, `cache: false`.
  """
  @spec member_of(String.t(), String.t(), keyword) :: [String.t()]
  def member_of(env_id, user_id, opts \\ []) do
    with {:ok, ch} <- conn_ctx(env_id, :read, opts),
         {:ok, u} <- user_uuid(user_id) do
      cache? = Keyword.get(opts, :cache, true)

      case cache? && Membership.get(ch.ctx.env_id, u) do
        {:ok, ids} -> ids
        _ -> read_member_of(env_id, ch, u, cache?)
      end
    else
      _ -> []
    end
  end

  # the live cohorts' ids bound the read to one primary-key range per cohort and drop deleted cohorts
  defp read_member_of(env_id, ch, u, cache?) do
    gen = Membership.gen(ch.ctx.env_id)

    live =
      case Tenancy.get_environment(env_id) do
        nil -> []
        env -> for id <- Repo.all(from c in live(env.project_id), select: c.id), do: coh_uuid(id)
      end

    sql = """
    SELECT DISTINCT toString(cohort_id) AS c FROM #{ch.ctx.database}.cohort_members FINAL
    WHERE env_id = {env:UUID} AND cohort_id IN {ids:Array(UUID)}
      AND user_id = #{ch.ctx.canon_fn}({u:UUID}) AND is_deleted = 0
    ORDER BY c
    """

    case query(ch, sql, %{"env" => ch.ctx.env_id, "u" => u, "ids" => live}, []) do
      {:ok, %{rows: rows}} ->
        ids = for [c] <- rows, do: Ket.ID.encode("coh", Ecto.UUID.dump!(c))
        if cache?, do: Membership.put(ch.ctx.env_id, u, gen, ids)
        ids

      {:error, _} ->
        []
    end
  end

  defp user_uuid("usr_" <> _ = id) do
    with {:ok, bin} <- Ket.ID.decode(id, "usr"), do: Ecto.UUID.load(bin)
  end

  defp user_uuid(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp user_uuid(_), do: :error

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
             SELECT toString(user_id) FROM #{members(ch)}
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
  The ids among `user_ids` (canonical `usr_` ids, at most #{@max_members_page}) that are live members of the cohort
  in `env_id` (CRM sync removals, 05 §14.3). `opts` as `members/3`.
  """
  @spec members_among(String.t(), Cohort.t(), [String.t()], keyword) ::
          {:ok, MapSet.t(String.t())} | {:error, Error.t()}
  def members_among(env_id, c, user_ids, opts \\ [])
  def members_among(_env_id, _c, [], _opts), do: {:ok, MapSet.new()}

  def members_among(env_id, %Cohort{} = c, user_ids, opts)
      when length(user_ids) <= @max_members_page do
    with {:ok, uuids} <- user_uuids(user_ids),
         {:ok, ch} <- ch(env_id, c, :read, opts),
         {:ok, %{rows: rows}} <-
           query(
             ch,
             """
             SELECT toString(user_id) FROM #{members(ch)}
             WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND user_id IN {ids:Array(UUID)}
             """,
             %{"env" => ch.ctx.env_id, "coh" => ch.cohort, "ids" => uuids},
             []
           ) do
      {:ok, MapSet.new(for [u] <- rows, do: Ket.ID.encode("usr", Ecto.UUID.dump!(u)))}
    end
  end

  @doc """
  The latest app user id of each of `user_ids` (canonical `usr_` ids, at most #{@max_members_page}) in `env_id`,
  over their merged identities: `%{usr_id => app_user_id}`, users without one left out (CRM sync matching on
  `app_user_id`, 05 §14.3). `opts` as `members/3`.
  """
  @spec app_user_ids(String.t(), Cohort.t(), [String.t()], keyword) ::
          {:ok, %{String.t() => String.t()}} | {:error, Error.t()}
  def app_user_ids(env_id, c, user_ids, opts \\ [])
  def app_user_ids(_env_id, _c, [], _opts), do: {:ok, %{}}

  def app_user_ids(env_id, %Cohort{} = c, user_ids, opts)
      when length(user_ids) <= @max_members_page do
    with {:ok, uuids} <- user_uuids(user_ids),
         {:ok, ch} <- ch(env_id, c, :read, opts),
         {:ok, %{rows: rows}} <-
           query(
             ch,
             """
             SELECT toString(u), app FROM (
               SELECT #{ch.ctx.canon_fn}(user_id) AS u, #{Ket.Analytics.dialect().merge(:arg_max_if, "app_user_id")} AS app
               FROM #{ch.ctx.database}.users
               WHERE env_id = {env:UUID} AND #{ch.ctx.canon_fn}(user_id) IN {ids:Array(UUID)}
               GROUP BY u
             ) WHERE app != ''
             """,
             %{"env" => ch.ctx.env_id, "ids" => uuids},
             []
           ) do
      {:ok, Map.new(rows, fn [u, app] -> {Ket.ID.encode("usr", Ecto.UUID.dump!(u)), app} end)}
    end
  end

  defp user_uuids(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case user_uuid(id) do
        {:ok, u} -> {:cont, {:ok, [u | acc]}}
        _ -> {:halt, bad("user ids must be usr_ ids")}
      end
    end)
  end

  @doc """
  One page of members with the latest value of up to #{@max_export_props} user properties each (02 §10.6
  consumers: exports). `opts`: `:properties` (keys), `:format` (`"json"` default, or `"csv"`: the page also as
  CSV text, header `user_id,<keys>`), `:limit` (1..#{@max_export_page}, default 1000), `:after`, `:mask` (a `MapSet`
  of keys whose set values become `"[pii]"`, OD-26), plus the ClickHouse options. Unset or deleted properties are nil
  (an empty CSV cell).
  """
  @spec export(String.t(), Cohort.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def export(env_id, %Cohort{} = c, opts \\ []) do
    keys = Enum.uniq(opts[:properties] || [])
    mask = opts[:mask] || MapSet.new()
    limit = opts |> Keyword.get(:limit, 1000) |> min(@max_export_page) |> max(1)

    with :ok <- export_keys(keys),
         {:ok, ch} <- ch(env_id, c, :read, opts),
         {:ok, after_uuid} <- after_uuid(opts[:after]),
         {:ok, %{rows: rows}} <- export_page(ch, keys, after_uuid, limit) do
      members =
        for [u | vals] <- rows do
          %{
            user_id: Ket.ID.encode("usr", Ecto.UUID.dump!(u)),
            properties: keys |> Enum.zip(vals) |> Map.new(&masked(&1, mask))
          }
        end

      out = %{
        members: members,
        next: if(length(members) == limit, do: List.last(members).user_id)
      }

      {:ok, if(opts[:format] == "csv", do: Map.put(out, :csv, to_csv(keys, members)), else: out)}
    end
  end

  defp export_keys(keys) do
    if length(keys) <= @max_export_props and
         Enum.all?(keys, &(is_binary(&1) and byte_size(&1) in 1..200)),
       do: :ok,
       else: bad("properties: at most #{@max_export_props} keys of 1..200 bytes")
  end

  defp export_page(ch, keys, after_uuid, limit) do
    page = """
    SELECT user_id FROM #{ch.ctx.database}.cohort_members FINAL
    WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0 AND user_id > {after:UUID}
    ORDER BY user_id LIMIT {n:UInt64}
    """

    idx = Enum.with_index(keys)
    cols = for {_, i} <- idx, do: ", anyIfOrNull(v, k = {k#{i}:String}) AS c#{i}"

    sql =
      if keys == [] do
        "SELECT toString(user_id) FROM (#{page}) ORDER BY user_id"
      else
        """
        SELECT toString(m.user_id)#{Enum.join(for({_, i} <- idx, do: ", p.c#{i}"))}
        FROM (#{page}) AS m
        LEFT JOIN (
          SELECT u#{Enum.join(cols)} FROM (
            SELECT #{ch.ctx.canon_fn}(user_id) AS u, key AS k, argMax(value, version) AS v,
                   argMax(is_deleted, version) AS d, argMax(value_type, version) AS vt
            FROM #{ch.ctx.database}.user_properties
            WHERE env_id = {env:UUID} AND key IN {keys:Array(String)}
              AND #{ch.ctx.canon_fn}(user_id) IN (#{page})
              AND (user_id IN (#{page}) OR user_id IN (
                SELECT from_user_id FROM #{ch.ctx.database}.user_id_overrides
                WHERE env_id = {env:UUID} AND to_user_id IN (#{page})))
            GROUP BY u, k HAVING d = 0 AND vt != 'null'
          ) GROUP BY u
        ) AS p ON p.u = m.user_id
        ORDER BY m.user_id
        SETTINGS join_use_nulls = 1
        """
      end

    params =
      idx
      |> Map.new(fn {k, i} -> {"k#{i}", k} end)
      |> Map.merge(%{
        "env" => ch.ctx.env_id,
        "coh" => ch.cohort,
        "after" => after_uuid,
        "n" => limit,
        "keys" => keys
      })

    query(ch, sql, params, [])
  end

  # user property values are stored JSON-encoded (02 §9.2)
  defp masked({k, v}, mask) do
    if v != nil and MapSet.member?(mask, k), do: {k, "[pii]"}, else: {k, prop_value(v)}
  end

  defp prop_value(nil), do: nil

  defp prop_value(v) do
    case Jason.decode(v) do
      {:ok, x} -> x
      _ -> v
    end
  end

  defp to_csv(keys, members) do
    rows = for m <- members, do: [m.user_id | Enum.map(keys, &csv_cell(m.properties[&1]))]

    Enum.map_join([["user_id" | keys] | rows], "", fn r ->
      Enum.map_join(r, ",", &csv_escape/1) <> "\r\n"
    end)
  end

  defp csv_cell(nil), do: ""

  # end users set these strings: a leading = + - @ tab or CR makes a spreadsheet run the cell as a formula
  defp csv_cell(v) when is_binary(v),
    do: if(String.starts_with?(v, ["=", "+", "-", "@", "\t", "\r"]), do: "'" <> v, else: v)

  defp csv_cell(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp csv_cell(v), do: Jason.encode!(v)

  defp csv_escape(v) do
    if String.contains?(v, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(v, "\"", "\"\"") <> "\"",
      else: v
  end

  @doc """
  Whether `user_id` (`usr_`) is a member of cohort `ref` (a `coh_` id, the cohort's key or its name) in `env_id`: one
  `cohort_members` point read (the bridge op `users.in_cohort`, 03 §5.4). `opts` as `members/3`.
  shortcut: matches the stored (canonical) id only; a pre-merge id reads as not a member until it is resolved (#27).
  """
  @spec member?(String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, boolean()} | {:error, Error.t()}
  def member?(env_id, project_id, ref, user_id, opts \\ []) do
    with {:ok, c} <- by_ref(project_id, ref),
         {:ok, user} <- member_user(user_id),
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

  # a key first, then a name
  defp by_ref(project_id, name) when is_binary(name) do
    by = fn field ->
      Repo.one(from c in live(project_id), where: field(c, ^field) == ^name, limit: 1)
    end

    case by.(:key) || by.(:name) do
      nil -> {:error, Error.new(:not_found, "cohort not found")}
      c -> {:ok, c}
    end
  end

  defp member_user(id) do
    case user_uuid(id) do
      {:ok, u} -> {:ok, u}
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
    with {:ok, ch} <- conn_ctx(env_id, mode, opts) do
      {:ok, Map.put(ch, :cohort, coh_uuid(c.id))}
    end
  end

  defp coh_uuid(id) do
    {:ok, bin} = Ket.ID.decode(id, "coh")
    Ecto.UUID.load!(bin)
  end

  defp conn_ctx(env_id, mode, opts) do
    cfg = Application.get_env(:ket, __MODULE__, [])
    pool = if mode == :read, do: :read, else: :batch

    with {:ok, ctx} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn],
             now: opts[:now]
           ) do
      {:ok, %{conn: opts[:conn] || cfg[:ch] || pool, ctx: ctx}}
    end
  end

  # the database `Ket.Analytics.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
