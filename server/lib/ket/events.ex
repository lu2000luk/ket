defmodule Ket.Events do
  @moduledoc """
  Event and property definitions of a project (02 §13): what `Ket.Events.Jobs.Discover` found in ClickHouse
  (names, first/last seen, 30-day volume, property types) plus what members curate (description, tags, `verified`,
  `hidden`, and the `pii` tag of a property). They feed autocomplete, the agent, the edge's `strict_schema` (an
  event name that is neither verified nor built-in is stored flagged `$unverified`) and its PII policy (a property
  tagged `hash` or `drop` is hashed or dropped before the WAL, 02 §3.8).

  A definition is its name: curating one that was never seen creates it (so a schema can be declared before the
  first event). Every curation change bumps the `config_version` of the project's environments and broadcasts
  `{:cfg_changed, :events, version}` on `cfg:<env_id>` after commit (01 §5.5), so the edge reloads at once.

  Bounds: at most 10,000 event and 10,000 property definitions per project; discovery skips new names past them.

  Send permissions (owner feedback 2026-12-05, R-45; `Ket.Events.EventPermission`): per event name or glob, the
  sender types, an allowlist, a property schema and a rate limit, at most 500 per project. A change reloads the
  edge like a curation change; `Ket.Ingest.EventRules` enforces them.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.Icon,
      Ket.Types.JSON
    ],
    exports: [Builtin, EventDefinition, EventPermission, PropertyDefinition, Jobs.Discover]

  import Ecto.Query

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Events.{Builtin, EventDefinition, EventPermission, PropertyDefinition}

  @max_defs 10_000
  @max_permissions 500
  @max_name 200
  @max_tags 20
  @max_tag 50

  @doc "The most definitions of each kind a project holds."
  def max_definitions, do: @max_defs

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc """
  The project's event definitions by name. Filters: `search` (substring of the name), `verified`, `hidden`
  (default: hidden ones excluded; `true` lists only hidden ones), `limit` (≤ 1000, default 100), `offset`.
  """
  @spec list_definitions(String.t(), map()) :: [EventDefinition.t()]
  def list_definitions(project_id, filters \\ %{}),
    do: project_id |> definitions(filters) |> page(filters) |> Repo.all()

  @doc "How many definitions match the filters of `list_definitions/2` (limit and offset aside)."
  @spec count_definitions(String.t(), map()) :: non_neg_integer()
  def count_definitions(project_id, filters \\ %{}),
    do: project_id |> definitions(filters) |> exclude(:order_by) |> Repo.aggregate(:count)

  defp definitions(project_id, filters) do
    from(d in EventDefinition, where: d.project_id == ^project_id, order_by: d.name)
    |> filter(:name, filters)
  end

  @doc "The project's property definitions by key, with the filters of `list_definitions/2` plus `pii` (boolean)."
  @spec list_properties(String.t(), map()) :: [PropertyDefinition.t()]
  def list_properties(project_id, filters \\ %{}),
    do: project_id |> properties(filters) |> page(filters) |> Repo.all()

  @doc "How many property definitions match the filters of `list_properties/2` (limit and offset aside)."
  @spec count_properties(String.t(), map()) :: non_neg_integer()
  def count_properties(project_id, filters \\ %{}),
    do: project_id |> properties(filters) |> exclude(:order_by) |> Repo.aggregate(:count)

  defp properties(project_id, filters) do
    q = from(d in PropertyDefinition, where: d.project_id == ^project_id, order_by: d.key)

    q =
      case filters[:pii] do
        true -> where(q, [d], not is_nil(d.pii))
        false -> where(q, [d], is_nil(d.pii))
        _ -> q
      end

    filter(q, :key, filters)
  end

  defp filter(q, field, filters) do
    q =
      case filters[:search] do
        s when is_binary(s) and s != "" ->
          where(q, [d], like(field(d, ^field), ^("%" <> escape(s) <> "%")))

        _ ->
          q
      end

    q =
      if is_boolean(filters[:verified]) and field == :name,
        do: where(q, [d], d.verified == ^filters[:verified]),
        else: q

    hidden = if is_boolean(filters[:hidden]), do: filters[:hidden], else: false
    where(q, [d], d.hidden == ^hidden)
  end

  # `%` and `\` are dropped (both databases treat `\` as the escape only with ESCAPE); `_` stays: as a one-character
  # wildcard it still matches itself, so snake_case names are found
  defp escape(s), do: String.replace(s, ["%", "\\"], "")

  defp page(q, filters) do
    q
    |> limit(^min(filters[:limit] || 100, 1000))
    |> offset(^(filters[:offset] || 0))
  end

  @doc "The definition of event `name`; a built-in that was never seen reads as an unsaved definition."
  @spec get_definition(String.t(), String.t()) :: {:ok, EventDefinition.t()} | {:error, Error.t()}
  def get_definition(project_id, name) do
    case Repo.get_by(EventDefinition, project_id: project_id, name: name) do
      nil ->
        if Builtin.builtin?(name),
          do: {:ok, %EventDefinition{project_id: project_id, name: name}},
          else: {:error, Error.new(:not_found, "no event #{inspect(name)} in this project")}

      d ->
        {:ok, d}
    end
  end

  @doc "The verified event names of the project (the edge's `strict_schema` set)."
  @spec verified_names(String.t()) :: MapSet.t(String.t())
  def verified_names(project_id) do
    from(d in EventDefinition,
      where: d.project_id == ^project_id and d.verified,
      select: d.name,
      limit: @max_defs
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "The property keys of the project tagged with any of `tags` (hidden ones included)."
  @spec tagged_properties(String.t(), [String.t()]) :: [String.t()]
  def tagged_properties(project_id, tags) do
    for {key, own} <-
          Repo.all(
            from d in PropertyDefinition,
              where: d.project_id == ^project_id,
              select: {d.key, d.tags}
          ),
        Enum.any?(own || [], &(&1 in tags)),
        do: key
  end

  @doc ~s(`%{key => "hash" | "drop"}` of the project's PII-tagged properties.)
  @spec pii_properties(String.t()) :: %{String.t() => String.t()}
  def pii_properties(project_id) do
    from(d in PropertyDefinition,
      where: d.project_id == ^project_id and not is_nil(d.pii),
      select: {d.key, d.pii},
      limit: @max_defs
    )
    |> Repo.all()
    |> Map.new()
  end

  # --- curation ---------------------------------------------------------------------------------------------------

  @doc """
  Sets `description`, `tags`, `verified`, `hidden` of event `name` (created when missing). Call it inside a write
  transaction (an Op): it bumps the environments' config version and broadcasts after commit.
  Returns the definition and its previous version (nil when new).
  """
  @spec update_definition(String.t(), String.t(), map()) ::
          {:ok, EventDefinition.t(), EventDefinition.t() | nil} | {:error, term()}
  def update_definition(project_id, name, attrs) do
    with :ok <- valid_name(name),
         {:ok, old} <- fetch_or_new(EventDefinition, project_id: project_id, name: name),
         {:ok, d} <- save(old, EventDefinition.changeset(old, attrs)) do
      changed(project_id)
      {:ok, d, if(old.inserted_at, do: old)}
    end
  end

  @doc "Sets `description`, `tags`, `hidden`, `pii` of property `key` (created when missing); as `update_definition/3`."
  @spec update_property(String.t(), String.t(), map()) ::
          {:ok, PropertyDefinition.t(), PropertyDefinition.t() | nil} | {:error, term()}
  def update_property(project_id, key, attrs) do
    with :ok <- valid_name(key),
         {:ok, old} <- fetch_or_new(PropertyDefinition, project_id: project_id, key: key),
         {:ok, d} <- save(old, PropertyDefinition.changeset(old, attrs)) do
      changed(project_id)
      {:ok, d, if(old.inserted_at, do: old)}
    end
  end

  defp valid_name(name) when is_binary(name) and name != "" and byte_size(name) <= @max_name,
    do: :ok

  defp valid_name(_), do: {:error, Error.new(:invalid_input, "a name is 1 to #{@max_name} bytes")}

  defp fetch_or_new(schema, by) do
    case Repo.get_by(schema, by) do
      nil ->
        if count(schema, by[:project_id]) >= @max_defs,
          do:
            {:error, Error.new(:limit_exceeded, "at most #{@max_defs} definitions per project")},
          else: {:ok, struct(schema, by)}

      d ->
        {:ok, d}
    end
  end

  defp count(schema, project_id),
    do: Repo.one(from(d in schema, where: d.project_id == ^project_id, select: count()))

  defp save(%{inserted_at: nil}, cs), do: Repo.insert(cs)
  defp save(_old, cs), do: Repo.update(cs)

  @doc false
  def validate_tags(cs) do
    Ecto.Changeset.validate_change(cs, :tags, fn :tags, tags ->
      if is_list(tags) and length(tags) <= @max_tags and
           Enum.all?(tags, &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_tag)),
         do: [],
         else: [tags: "at most #{@max_tags} tags of 1 to #{@max_tag} bytes"]
    end)
  end

  # --- send permissions -------------------------------------------------------------------------------------------

  @doc "The project's send permissions by pattern (enabled ones only with `enabled_only: true`)."
  @spec list_permissions(String.t(), keyword()) :: [EventPermission.t()]
  def list_permissions(project_id, opts \\ []) do
    q = from(p in EventPermission, where: p.project_id == ^project_id, order_by: p.pattern)
    q = if opts[:enabled_only], do: where(q, [p], p.enabled), else: q
    Repo.all(q)
  end

  @doc "One send permission by pattern."
  @spec get_permission(String.t(), String.t()) :: {:ok, EventPermission.t()} | {:error, Error.t()}
  def get_permission(project_id, pattern) do
    case Repo.get_by(EventPermission, project_id: project_id, pattern: pattern) do
      nil -> {:error, Error.new(:not_found, "no send permission for #{pattern}")}
      p -> {:ok, p}
    end
  end

  @doc """
  Creates or replaces the send permission of `pattern` (fields not in `attrs` keep their value; a new one starts
  with any sender, an empty allowlist, no schema and no rate limit). Call it inside a write transaction (an Op).
  Returns the permission and its previous version (nil when new).
  """
  @spec put_permission(String.t(), String.t(), map()) ::
          {:ok, EventPermission.t(), EventPermission.t() | nil} | {:error, term()}
  def put_permission(project_id, pattern, attrs) do
    with :ok <- valid_name(pattern),
         {:ok, old} <- permission_or_new(project_id, pattern),
         {:ok, p} <- save(old, EventPermission.changeset(old, attrs)) do
      changed(project_id)
      {:ok, p, if(old.inserted_at, do: old)}
    end
  end

  @doc "Deletes the send permission of `pattern`; returns the deleted row."
  @spec delete_permission(String.t(), String.t()) ::
          {:ok, EventPermission.t()} | {:error, Error.t()}
  def delete_permission(project_id, pattern) do
    with {:ok, p} <- get_permission(project_id, pattern),
         {:ok, p} <- Repo.delete(p) do
      changed(project_id)
      {:ok, p}
    end
  end

  defp permission_or_new(project_id, pattern) do
    case Repo.get_by(EventPermission, project_id: project_id, pattern: pattern) do
      nil ->
        n =
          Repo.one(
            from(p in EventPermission, where: p.project_id == ^project_id, select: count())
          )

        if n >= @max_permissions,
          do:
            {:error,
             Error.new(
               :limit_exceeded,
               "at most #{@max_permissions} send permissions per project"
             )},
          else: {:ok, %EventPermission{project_id: project_id, pattern: pattern}}

      p ->
        {:ok, p}
    end
  end

  # 01 §5.5: the edge (`Ket.Ingest.EnvConfig`) reloads the env on this message
  defp changed(project_id) do
    for env <- Tenancy.list_environments(project_id) do
      version = Tenancy.bump_config_version(env.id)

      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(Ket.PubSub, "cfg:" <> env.id, {:cfg_changed, :events, version})
      end)
    end

    :ok
  end

  # --- discovery --------------------------------------------------------------------------------------------------

  @doc """
  Records what discovery found for a project: `events` `%{name => %{first_seen, last_seen, volume_30d}}` and
  `properties` `%{key => %{type, last_seen}}`. Existing rows keep their curation and `first_seen` (set when still
  nil); new names past the per-project bound are skipped. Returns the rows written.
  """
  @spec record_discovered(String.t(), map(), map()) :: %{
          events: non_neg_integer(),
          properties: non_neg_integer()
        }
  def record_discovered(project_id, events, properties) do
    now = DateTime.utc_now()

    event_row = fn row, d ->
      Map.merge(row, %{
        first_seen: d.first_seen,
        last_seen: d.last_seen,
        volume_30d: d.volume_30d,
        tags: [],
        verified: false,
        hidden: false
      })
    end

    prop_row = fn row, d ->
      Map.merge(row, %{
        type: d.type,
        first_seen: d.last_seen,
        last_seen: d.last_seen,
        tags: [],
        hidden: false
      })
    end

    %{
      events:
        upsert(
          {EventDefinition, :name, [:last_seen, :volume_30d, :updated_at]},
          project_id,
          events,
          now,
          event_row
        ),
      properties:
        upsert(
          {PropertyDefinition, :key, [:type, :last_seen, :updated_at]},
          project_id,
          properties,
          now,
          prop_row
        )
    }
  end

  defp upsert(_spec, _project_id, found, _now, _row) when found == %{}, do: 0

  defp upsert({schema, field, replace}, project_id, found, now, row) do
    names = found |> Map.keys() |> Enum.filter(&(byte_size(&1) in 1..@max_name))

    # chunked: SQLite binds one variable per `in` element (at most 32,766), and dynamic keys exceed that
    existing =
      names
      |> Enum.chunk_every(1000)
      |> Enum.flat_map(fn chunk ->
        from(d in schema,
          where: d.project_id == ^project_id and field(d, ^field) in ^chunk,
          select: {field(d, ^field), d.first_seen}
        )
        |> Repo.all()
      end)
      |> Map.new()

    room = max(@max_defs - count(schema, project_id), 0)
    {old, new} = Enum.split_with(names, &Map.has_key?(existing, &1))

    # a row declared (Op) before discovery saw it has no `first_seen` yet: those also take discovery's
    {unseen, seen} = Enum.split_with(old, &is_nil(existing[&1]))

    write(
      schema,
      field,
      replace,
      seen ++ Enum.take(Enum.sort(new), room),
      project_id,
      found,
      now,
      row
    ) +
      write(schema, field, [:first_seen | replace], unseen, project_id, found, now, row)
  end

  defp write(schema, field, replace, names, project_id, found, now, row) do
    names
    |> Enum.map(
      &row.(
        %{:project_id => project_id, field => &1, inserted_at: now, updated_at: now},
        found[&1]
      )
    )
    |> Enum.chunk_every(500)
    |> Enum.reduce(0, fn chunk, n ->
      {k, _} =
        Repo.insert_all(schema, chunk,
          on_conflict: {:replace, replace},
          conflict_target: [:project_id, field]
        )

      n + k
    end)
  end
end
