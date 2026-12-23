defmodule Ket.Annotations do
  @moduledoc """
  Chart annotations (22 §19–§20, R-41, #431): notes on the time charts of a project, a dashboard or an insight, a
  moment or a range, for one env or every env of the project.

    * **Rows** (`Ket.Annotations.Annotation`, `ann_`): written by members (`kind` `manual`), the API, SDKs, the
      CLI and scripts (`api`), and automatically (`Ket.Annotations.Auto`, `source` `auto`) from the internal event
      bus for deploys, releases, flag changes, experiments, incidents, broadcasts, script deploys and AI routing
      changes, one row per entity (`(project, kind, source_ref)` unique, so a redelivered event never duplicates).
    * **Visibility**: a row shows unless it is hidden (`hide/2`, kept with `hidden_at`) or its automatic kind is
      turned off or does not apply to its env (`Ket.Annotations.Settings`, `rules/1`). Turning a kind off hides its
      rows; they stay and come back when it is turned on.
    * **Retention**: manual and API rows are kept until deleted; automatic ones for `retention_days` (default 2
      years), pruned daily (`Ket.Annotations.Jobs.Prune`, `prune/1`).

    * **Changes**: every write emits the telemetry event `[:ket, :annotations, :changed]` (`%{op, annotation, by}`,
      `op` `:upserted` or `:deleted`, `by` the install that wrote it), which the Grafana sync pushes from (22 §21,
      `Ket.Integrations.Annotations`). Its state per install is the row's `grafana` column, changed only through
      `sync/3`.

  The Ops `annotations.*`, the webhook events `annotation.*` and `include: ["annotations"]` on `insights.run`,
  `insights.query` and `dashboards.get` are in `Ket.Ops.Annotations`.
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy, Ket.Types.JSON],
    exports: [Annotation, Auto, Settings, Jobs.Prune]

  import Ecto.Query, only: [from: 2, where: 3, dynamic: 2, lock: 2]

  alias Ket.Annotations.{Annotation, Auto, Jobs, Settings}
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Repo.Page

  @max_overlapping 200
  @day 86_400

  @doc "The Oban crontab entry of the daily prune."
  def jobs, do: [crontab: [Jobs.Prune.cron()]]

  @doc "Attaches the automatic annotations' bus handler at boot (`Ket.Annotations.Auto.attach/0`)."
  def child_specs,
    do: [Supervisor.child_spec({Task, &Auto.attach/0}, id: Auto)]

  # --- reads -----------------------------------------------------------------------------------------------------

  @doc """
  A page of the project's annotations, newest first. Filters (nil = any): `env_id` (that env's rows and the
  project-wide ones), `scope` and `scope_id`, `kinds`, `from`/`to` (`DateTime`, rows overlapping the range), `tags`
  (any of them), `q` (text search), `include_hidden` (also hidden rows and rows of kinds turned off).
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Annotation.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    q =
      from(a in Annotation, where: a.project_id == ^project_id)
      |> by_env(f[:env_id])
      |> by_scope(f[:scope], f[:scope_id])
      |> by_kinds(f[:kinds])
      |> by_range(f[:from], f[:to])
      |> by_tags(f[:tags])

    q = if f[:include_hidden], do: q, else: where(q, [a], ^visible(rules(project_id)))

    q
    |> Page.search([:text], f[:q])
    |> Page.query([desc: :starts_at, desc: :id], page[:limit], page[:after])
  end

  @doc """
  The visible annotations of a chart over `from`..`to` (at most #{@max_overlapping}, oldest first): the project's,
  plus those of `dashboard_id` and of `insight_ids` when given, of `env_id` (and project-wide) when given.
  """
  @spec overlapping(String.t(), map()) :: [Annotation.t()]
  def overlapping(project_id, o) do
    scope =
      Enum.reduce(
        [{"dashboard", List.wrap(o[:dashboard_id])}, {"insight", List.wrap(o[:insight_ids])}],
        dynamic([a], a.scope == "project"),
        fn
          {_, []}, acc -> acc
          {s, ids}, acc -> dynamic([a], ^acc or (a.scope == ^s and a.scope_id in ^ids))
        end
      )

    from(a in Annotation,
      where: a.project_id == ^project_id,
      order_by: [asc: a.starts_at, asc: a.id],
      limit: @max_overlapping
    )
    |> where([a], ^scope)
    |> where([a], ^visible(rules(project_id)))
    |> by_env(o[:env_id])
    |> by_range(o[:from], o[:to])
    |> Repo.all()
  end

  @spec get(String.t(), String.t()) :: {:ok, Annotation.t()} | {:error, Error.t()}
  def get(project_id, id) do
    case Ket.ID.decode(id, "ann") do
      {:ok, _} ->
        case Repo.get_by(Annotation, id: id, project_id: project_id) do
          nil -> not_found()
          a -> {:ok, a}
        end

      _ ->
        not_found()
    end
  end

  defp not_found, do: {:error, Error.new(:not_found, "annotation not found")}

  defp by_env(q, nil), do: q
  defp by_env(q, env), do: where(q, [a], a.env_id == ^env or is_nil(a.env_id))

  defp by_scope(q, nil, _), do: q
  defp by_scope(q, s, nil), do: where(q, [a], a.scope == ^s)
  defp by_scope(q, s, id), do: where(q, [a], a.scope == ^s and a.scope_id == ^id)

  defp by_kinds(q, k) when k in [nil, []], do: q
  defp by_kinds(q, kinds), do: where(q, [a], a.kind in ^kinds)

  # a row overlaps when it starts before `to` and ends (an open range: never) at or after `from`
  defp by_range(q, from, to) do
    q = if to, do: where(q, [a], a.starts_at < type(^to, :utc_datetime_usec)), else: q

    # column against parameter on both sides (no COALESCE): SQLite compares a bare expression without affinity
    if from,
      do:
        where(
          q,
          [a],
          a.open or a.ends_at >= type(^from, :utc_datetime_usec) or
            (is_nil(a.ends_at) and a.starts_at >= type(^from, :utc_datetime_usec))
        ),
      else: q
  end

  defp by_tags(q, t) when t in [nil, []], do: q

  defp by_tags(q, tags) do
    # `tags` is a JSON array (jsonb / TEXT): match the quoted tag in its text on both dialects
    any =
      Enum.reduce(tags, dynamic([_a], false), fn tag, acc ->
        pattern = "%" <> String.replace(Jason.encode!(tag), ~r/[\\%_]/, "\\\\\\0") <> "%"
        dynamic([a], ^acc or fragment("CAST(? AS TEXT) LIKE ? ESCAPE '\\'", a.tags, ^pattern))
      end)

    where(q, [a], ^any)
  end

  # --- visibility --------------------------------------------------------------------------------------------------

  @doc """
  The project's visibility rules: per automatic kind `{enabled, envs}` with `envs` `:all` or the env ids its rows
  show in (rows without an env always show).
  """
  @spec rules(String.t()) :: %{String.t() => {boolean(), :all | [String.t()]}}
  def rules(project_id) do
    s = settings(project_id)
    prod = for e <- Tenancy.list_environments(project_id), e.kind == :production, do: e.id

    Map.new(Annotation.auto_kinds(), fn k ->
      entry = Map.get(s.kinds, k, %{})
      {k, {Map.get(entry, "enabled", Settings.default_enabled?(k)), envs(entry["envs"], k, prod)}}
    end)
  end

  defp envs(nil, kind, prod), do: if(Settings.production_only?(kind), do: prod, else: :all)
  defp envs(list, _kind, _prod), do: list

  @doc "Whether `a` shows under `rules` (`rules/1`)."
  @spec visible?(Annotation.t(), map()) :: boolean()
  def visible?(%Annotation{hidden_at: %DateTime{}}, _rules), do: false

  def visible?(%Annotation{kind: k, env_id: env}, rules) do
    case Map.get(rules, k) do
      nil -> true
      {false, _} -> false
      {true, :all} -> true
      {true, envs} -> env == nil or env in envs
    end
  end

  defp visible(rules) do
    Enum.reduce(rules, dynamic([a], is_nil(a.hidden_at)), fn
      {k, {false, _}}, acc ->
        dynamic([a], ^acc and a.kind != ^k)

      {_k, {true, :all}}, acc ->
        acc

      {k, {true, envs}}, acc ->
        dynamic([a], ^acc and (a.kind != ^k or is_nil(a.env_id) or a.env_id in ^envs))
    end)
  end

  # --- writes ------------------------------------------------------------------------------------------------------

  @doc "Creates an annotation of the project (`attrs` as `Annotation.changeset/2` takes them)."
  @spec create(String.t(), map()) :: {:ok, Annotation.t()} | {:error, Ecto.Changeset.t()}
  def create(project_id, attrs),
    do:
      %Annotation{project_id: project_id}
      |> Annotation.changeset(attrs)
      |> Repo.insert()
      |> changed()

  # after the write (in the caller's transaction when it has one)
  defp changed(result, op \\ :upserted, by \\ nil)

  defp changed({:ok, %Annotation{} = a} = ok, op, by) do
    :telemetry.execute([:ket, :annotations, :changed], %{}, %{op: op, annotation: a, by: by})
    ok
  end

  defp changed(other, _op, _by), do: other

  @doc "Changes `text`, `starts_at`, `ends_at`, `tags`, `color`, `scope`/`scope_id`, `env_id`, `url`."
  @spec update(Annotation.t(), map()) :: {:ok, Annotation.t()} | {:error, Ecto.Changeset.t()}
  def update(%Annotation{} = a, attrs) do
    attrs =
      Map.take(attrs, [
        :text,
        :starts_at,
        :ends_at,
        :tags,
        :color,
        :scope,
        :scope_id,
        :env_id,
        :url
      ])

    a |> Annotation.changeset(attrs) |> Repo.update() |> changed()
  end

  @spec delete(Annotation.t(), String.t() | nil) ::
          {:ok, Annotation.t()} | {:error, Ecto.Changeset.t()}
  def delete(%Annotation{} = a, by \\ nil),
    do: a |> Repo.delete(stale_error_field: :id) |> changed(:deleted, by)

  @doc "Hides `a` (kept; `unhide/1` restores it), recording who."
  @spec hide(Annotation.t(), String.t() | nil) :: {:ok, Annotation.t()}
  def hide(%Annotation{hidden_at: %DateTime{}} = a, _by), do: {:ok, a}

  def hide(%Annotation{} = a, by),
    do:
      a
      |> Ecto.Changeset.change(hidden_at: DateTime.utc_now(), hidden_by: by)
      |> Repo.update()
      |> changed()

  @spec unhide(Annotation.t()) :: {:ok, Annotation.t()}
  def unhide(%Annotation{} = a),
    do: a |> Ecto.Changeset.change(hidden_at: nil, hidden_by: nil) |> Repo.update() |> changed()

  @doc """
  Writes an automatic annotation (`source` `auto`): inserts it, or updates the row with the same `kind` and
  `source_ref` (a redelivered event changes nothing; a range's end event closes it). The start of a range keeps
  the earliest time seen; a late start event never reopens a range that already ended after it. `hidden_at` is
  kept.
  """
  @spec upsert_auto(String.t(), map()) :: {:ok, Annotation.t()} | {:error, term()}
  def upsert_auto(project_id, %{kind: _, source_ref: ref} = attrs) when is_binary(ref) do
    attrs = Map.merge(%{source: "auto", scope: "project"}, attrs)

    write = fn -> Repo.transact_write(fn -> write_auto(project_id, attrs) end) end

    case write.() do
      # a concurrent writer inserted the same row first (Postgres): update it
      {:error, %Ecto.Changeset{errors: [{:project_id, _} | _]}} -> write.()
      other -> other
    end
    |> changed()
  end

  defp write_auto(project_id, attrs) do
    case Repo.get_by(Annotation,
           project_id: project_id,
           kind: attrs.kind,
           source_ref: attrs.source_ref
         ) do
      nil ->
        %Annotation{project_id: project_id} |> Annotation.changeset(attrs) |> Repo.insert()

      a ->
        a |> Annotation.changeset(merge_auto(a, attrs)) |> Repo.update()
    end
  end

  defp merge_auto(a, attrs) do
    stale_start? =
      attrs[:open] == true and not a.open and a.ends_at != nil and
        DateTime.compare(a.ends_at, attrs.starts_at) != :lt

    attrs = if stale_start?, do: Map.drop(attrs, [:open, :ends_at]), else: attrs

    attrs
    |> Map.put(:starts_at, earliest(a.starts_at, attrs.starts_at))
    |> Map.drop([:source, :scope])
  end

  defp earliest(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  # --- the Grafana sync (22 §21) -------------------------------------------------------------------------------------

  @doc "The annotation `id` of any project, or nil."
  @spec fetch(String.t()) :: Annotation.t() | nil
  def fetch(id) do
    case Ket.ID.decode(id, "ann") do
      {:ok, _} -> Repo.get(Annotation, id)
      _ -> nil
    end
  end

  @doc "The row install `int` created from its remote annotation (`source_ref`), or nil."
  @spec imported(String.t(), String.t()) :: Annotation.t() | nil
  def imported(project_id, ref),
    do: Repo.get_by(Annotation, project_id: project_id, kind: "grafana", source_ref: ref)

  @doc "The project's rows overlapping `from`..`to` that install `int` has a sync state on."
  @spec synced(String.t(), String.t(), DateTime.t(), DateTime.t()) :: [Annotation.t()]
  def synced(project_id, int, from, to) do
    from(a in Annotation, where: a.project_id == ^project_id)
    |> by_range(from, to)
    |> where([a], fragment("CAST(? AS TEXT) LIKE ?", a.grafana, ^"%\"#{int}\"%"))
    |> Repo.all()
  end

  @doc "Ket's own project-wide rows overlapping `from`..`to` without a sync state of install `int`, newest first."
  @spec unsynced(String.t(), String.t(), DateTime.t(), DateTime.t(), pos_integer()) ::
          [Annotation.t()]
  def unsynced(project_id, int, from, to, limit) do
    from(a in Annotation,
      where:
        a.project_id == ^project_id and a.scope == "project" and a.source != "grafana" and
          is_nil(a.hidden_at),
      order_by: [desc: a.starts_at],
      limit: ^limit
    )
    |> by_range(from, to)
    |> where([a], fragment("CAST(? AS TEXT) NOT LIKE ?", a.grafana, ^"%\"#{int}\"%"))
    |> Repo.all()
  end

  @doc """
  Creates a row of source `grafana` from install `int`'s remote annotation, with its sync `state`
  (`attrs` as `create/2`, plus `source_ref`).
  """
  @spec import_row(String.t(), String.t(), map(), map()) ::
          {:ok, Annotation.t()} | {:error, Ecto.Changeset.t()}
  def import_row(project_id, int, attrs, state) do
    %Annotation{project_id: project_id, grafana: %{int => state}}
    |> Annotation.changeset(Map.merge(attrs, %{kind: "grafana", source: "grafana"}))
    |> Repo.insert()
    |> changed(:upserted, int)
  end

  @doc """
  Changes install `int`'s sync state of row `id` under the row's lock: `fun` gets the row and its state (nil
  without one) and returns `{:ok, state, attrs}` (nil drops the state; `attrs` changes the row too, also
  `hidden_at`/`hidden_by`) or `{:error, reason}`, which changes nothing. `{:error, :gone}` when the row is deleted.
  """
  @spec sync(String.t(), String.t(), (Annotation.t(), map() | nil ->
                                        {:ok, map() | nil, map()} | {:error, term()})) ::
          {:ok, Annotation.t()} | {:error, term()}
  def sync(id, int, fun) do
    Repo.transact_write(fn ->
      q = from(a in Annotation, where: a.id == ^id)
      q = if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q

      with %Annotation{} = a <- Repo.one(q),
           {:ok, state, attrs} <- fun.(a, (a.grafana || %{})[int]) do
        write_sync(a, int, state, attrs)
      else
        nil -> {:error, :gone}
        {:error, _} = e -> e
      end
    end)
    |> case do
      {:ok, {a, true}} -> changed({:ok, a}, :upserted, int)
      {:ok, {a, false}} -> {:ok, a}
      error -> error
    end
  end

  defp write_sync(a, int, state, attrs) do
    grafana =
      if state, do: Map.put(a.grafana || %{}, int, state), else: Map.delete(a.grafana || %{}, int)

    {hide, attrs} = Map.split(attrs, [:hidden_at, :hidden_by])
    changed? = attrs != %{} or hide != %{}

    cs =
      a
      |> Annotation.changeset(attrs)
      |> Ecto.Changeset.change(Map.put(hide, :grafana, grafana))

    # the sync state alone is no edit: `updated_at` stays (the pull compares it with Grafana's `updated`)
    cs = if changed?, do: cs, else: Ecto.Changeset.force_change(cs, :updated_at, a.updated_at)

    case Repo.update(cs) do
      {:ok, new} -> {:ok, {new, changed?}}
      error -> error
    end
  end

  # --- settings ----------------------------------------------------------------------------------------------------

  @doc "The project's annotation settings (the defaults when none are stored)."
  @spec settings(String.t()) :: Settings.t()
  def settings(project_id),
    do: Repo.get_by(Settings, project_id: project_id) || %Settings{project_id: project_id}

  @doc """
  Changes the settings: `kinds` is merged per kind (`%{kind => %{"enabled", "envs"}}`; a kind set to nil drops
  its override), `retention_days` replaced. `envs` must be envs of the project. `{:ok, {old, new}}`.
  """
  @spec update_settings(String.t(), map()) ::
          {:ok, {Settings.t(), Settings.t()}} | {:error, Error.t() | Ecto.Changeset.t()}
  def update_settings(project_id, patch) do
    old = settings(project_id)
    kinds = merge_kinds(old.kinds, patch[:kinds])

    attrs =
      %{kinds: kinds}
      |> then(
        &if(patch[:retention_days],
          do: Map.put(&1, :retention_days, patch[:retention_days]),
          else: &1
        )
      )

    with :ok <- known_envs(project_id, kinds),
         {:ok, new} <- old |> Settings.changeset(attrs) |> Repo.insert_or_update(),
         do: {:ok, {old, new}}
  end

  defp merge_kinds(old, nil), do: old

  defp merge_kinds(old, patch) when is_map(patch) do
    Enum.reduce(patch, old, fn
      {k, nil}, acc ->
        Map.delete(acc, to_string(k))

      {k, v}, acc when is_map(v) ->
        Map.update(acc, to_string(k), stringify(v), &Map.merge(&1, stringify(v)))

      {k, v}, acc ->
        Map.put(acc, to_string(k), v)
    end)
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp known_envs(project_id, kinds) do
    ids = MapSet.new(Tenancy.list_environments(project_id), & &1.id)

    unknown =
      for {_k, %{"envs" => envs}} when is_list(envs) <- kinds,
          e <- envs,
          not MapSet.member?(ids, e),
          do: e

    case unknown do
      [] ->
        :ok

      [e | _] ->
        {:error, Error.new(:invalid_input, "#{inspect(e)} is not an environment of the project")}
    end
  end

  # --- retention ---------------------------------------------------------------------------------------------------

  @doc "Deletes automatic annotations past their project's `retention_days` (ended ranges and moments); the count."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    custom = Map.new(Repo.all(from s in Settings, select: {s.project_id, s.retention_days}))
    earliest_cut = DateTime.add(now, -30 * @day)

    projects =
      Repo.all(
        from a in Annotation,
          where: a.source == "auto" and a.starts_at < type(^earliest_cut, :utc_datetime_usec),
          distinct: true,
          select: a.project_id
      )

    projects
    |> Enum.map(fn p ->
      cut = DateTime.add(now, -Map.get(custom, p, 730) * @day)

      {n, _} =
        Repo.delete_all(
          from a in Annotation,
            where:
              a.project_id == ^p and a.source == "auto" and not a.open and
                (a.ends_at < type(^cut, :utc_datetime_usec) or
                   (is_nil(a.ends_at) and a.starts_at < type(^cut, :utc_datetime_usec)))
        )

      n
    end)
    |> Enum.sum()
  end
end
