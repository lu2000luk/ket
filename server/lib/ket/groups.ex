defmodule Ket.Groups do
  @moduledoc """
  Groups (accounts, 02 §2.1, §7.3): the per-project group type registry, the ingest step that maps an event's
  `groups` to the `events.group_0..4` columns (02 §6.5 step 7), and reads of one group's properties.

  A project has at most 5 group types. A type gets the lowest free index the first time a trusted event names it
  (secret key, or a verified user token) or `update_type/3` creates it, and keeps it for good, so the
  `group_<index>` column of stored events never changes meaning. Events naming a sixth type keep their other
  groups and count an ingestion warning `group_type_limit`; an untrusted (public-key) event naming a type that
  does not exist yet counts `group_type_unknown`, so end users cannot use up the 5 slots.

  `$groupidentify` (`group(type, key, props)`) also writes its `set` map to `group_properties` (one row per key,
  `version` = event time in ms, so the latest event wins), `set_once` keys (the earliest wins, a `set` beats
  them) and `unset` keys (deleted). Values are JSON text, like `user_properties`.

  A type's `name` never changes (ingest matches events by it); `update_type/3` sets its dashboard labels
  `display_name` and `display_name_plural`, creating the type when it is new. Reads over ClickHouse beyond `get/5` are in `Ket.Groups.Read`.
  """
  use Boundary,
    deps: [Ket.Analytics, Ket.Error, Ket.ID, Ket.Query, Ket.Repo, Ket.Tenancy],
    exports: [Type]

  import Ecto.Query
  require Logger

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Groups.{Read, Type}

  @max_types 5
  @max_name 64
  @max_key 200
  @table :ket_group_types
  @ttl_ms 10_000
  @columns {:group_0, :group_1, :group_2, :group_3, :group_4}

  @doc "The most group types a project can have."
  def max_types, do: @max_types

  @doc "The project's group types, by index."
  @spec list_types(String.t()) :: [struct()]
  def list_types(project_id),
    do: Repo.all(from t in Type, where: t.project_id == ^project_id, order_by: t.type_index)

  @doc "`%{name => index}` of the project's group types."
  @spec type_indexes(String.t()) :: %{String.t() => 0..4}
  def type_indexes(project_id), do: Map.new(list_types(project_id), &{&1.name, &1.type_index})

  @doc """
  The index of group type `name`, registering it when new. Concurrent registrations (other nodes) are settled
  by the table's unique keys: a lost race re-reads and retries.
  """
  @spec register(String.t(), String.t()) :: {:ok, 0..4} | {:error, Error.t()}
  def register(project_id, name, tries \\ @max_types + 1)

  def register(_project_id, name, _tries)
      when not is_binary(name) or byte_size(name) not in 1..@max_name,
      do: {:error, Error.new(:invalid_input, "a group type name is 1..#{@max_name} bytes")}

  def register(project_id, name, tries) do
    types = type_indexes(project_id)
    taken = Map.values(types)

    cond do
      Map.has_key?(types, name) ->
        {:ok, types[name]}

      map_size(types) >= @max_types ->
        {:error,
         Error.new(:invalid_input, "a project has at most #{@max_types} group types", %{
           reason: "group_type_limit"
         })}

      tries == 0 ->
        {:error, Error.new(:unavailable, "group type registration kept conflicting")}

      true ->
        i = Enum.find(0..(@max_types - 1), &(&1 not in taken))

        row = %{
          project_id: project_id,
          type_index: i,
          name: name,
          inserted_at: DateTime.utc_now()
        }

        Repo.insert_all(Type, [row], on_conflict: :nothing)
        register(project_id, name, tries - 1)
    end
  end

  # ---- ingest (02 §6.5 step 7) ----

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc """
  Ingest step: events with groups (or a `$groupidentify`) become `{event, columns}` with `group_<i>` set and,
  for `$groupidentify`, `group_type_index`/`group_key` (read by `Ket.Ingest.Rows` for `group_properties`).
  Returns the events and warning counts. Without groups it reads nothing; an app DB failure keeps the events
  without group columns (logged), so ingest never fails on it.
  """
  @spec enrich(String.t(), [tuple()]) :: {[tuple() | {tuple(), map()}], map()}
  def enrich(env_id, events) do
    if Enum.all?(events, &(pairs(&1) == [])) do
      {events, %{}}
    else
      case snapshot(env_id) do
        nil ->
          {events, %{}}

        snap ->
          {events, {snap, ws}} = Enum.map_reduce(events, {snap, %{}}, &enrich_event/2)
          cache(env_id, snap)
          {events, ws}
      end
    end
  end

  defp enrich_event(ev, acc) do
    case pairs(ev) do
      [] ->
        {ev, acc}

      pairs ->
        # only trusted events (secret key, verified user token: element 14) register a new type, so public-key
        # end users cannot fill the project's 5 slots for good
        new? = elem(ev, 13) == true
        {cols, acc} = Enum.reduce(pairs, {%{}, acc}, &column(&1, &2, new?))
        {with_identify(ev, cols, elem(acc, 0)), acc}
    end
  end

  defp column({type, key}, {cols, {snap, ws}}, new?) do
    case index(snap, type, new?) do
      {:ok, i, snap} -> {Map.put(cols, elem(@columns, i), key), {snap, ws}}
      {:error, code, snap} -> {cols, {snap, Map.update(ws, code, 1, &(&1 + 1))}}
    end
  end

  # a `$groupidentify` also carries the group it names, for its group_properties rows
  defp with_identify(ev, cols, {_, types}) do
    cols =
      with {type, key} <- identified(ev),
           %{^type => i} <- types,
           do: Map.merge(cols, %{group_type_index: i, group_key: key}),
           else: (_ -> cols)

    if cols == %{}, do: ev, else: {ev, cols}
  end

  # {type, key} pairs of an event: its `groups`, plus the group a `$groupidentify` names
  defp pairs(ev) do
    own = for {t, k} <- elem(ev, 12), valid?(t, k), do: {t, k}

    case identified(ev) do
      nil -> own
      pair -> Enum.uniq([pair | own])
    end
  end

  defp identified(ev) when elem(ev, 0) == "$groupidentify" do
    with text when is_binary(text) <- elem(ev, 8),
         %{"$group_type" => t, "$group_key" => k} <- decode(text),
         true <- valid?(t, k) do
      {t, k}
    else
      _ -> nil
    end
  end

  defp identified(_), do: nil

  defp valid?(t, k),
    do:
      is_binary(t) and byte_size(t) in 1..@max_name and is_binary(k) and
        byte_size(k) in 1..@max_key

  defp decode(text) do
    :json.decode(text)
  catch
    _, _ -> nil
  end

  defp index({project_id, types} = snap, type, new?) do
    case types do
      %{^type => i} ->
        {:ok, i, snap}

      _ when map_size(types) >= @max_types ->
        {:error, :group_type_limit, snap}

      _ when not new? ->
        {:error, :group_type_unknown, snap}

      _ ->
        case register(project_id, type) do
          {:ok, i} -> {:ok, i, {project_id, Map.put(types, type, i)}}
          {:error, _} -> {:error, :group_type_limit, snap}
        end
    end
  end

  # {project_id, %{name => index}} of the env, cached per node for 10 s; nil for an unknown env or a DB error
  defp snapshot(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {snap, expires} when expires > now -> snap
      _ -> load(env_id)
    end
  end

  defp load(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> nil
      env -> cache(env_id, {env.project_id, type_indexes(env.project_id)})
    end
  rescue
    e ->
      Logger.warning("group types of #{env_id} unavailable: #{Exception.message(e)}")
      nil
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, snap, expires}] -> {snap, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp cache(env_id, snap) do
    :ets.insert(@table, {env_id, snap, System.monotonic_time(:millisecond) + @ttl_ms})
    snap
  rescue
    ArgumentError -> snap
  end

  # ---- reads ----

  @doc """
  One group's current properties (`%{key => value}`) in `env_id`, from `group_properties`. `opts`: `:conn`
  (default `:read`), `:database` (default `ket`). `not_found` for an unknown type or a group without
  properties.
  """
  @spec get(String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:error, Error.t()}
  def get(env_id, project_id, type, key, opts \\ []) do
    with {:ok, i} <- fetch_index(project_id, type),
         {:ok, env} <- env_uuid(env_id) do
      db = Keyword.get(opts, :database, "ket")
      true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)

      sql = """
      SELECT key, argMax(value, version)
      FROM #{db}.group_properties
      WHERE env_id = {e:UUID} AND group_type_index = {t:UInt8} AND group_key = {k:String}
      GROUP BY key HAVING argMax(is_deleted, version) = 0
      """

      params = %{"e" => env, "t" => i, "k" => key}

      case Ket.Analytics.query({sql, params}, conn: opts[:conn] || :read) do
        {:ok, %{rows: []}} ->
          {:error, Error.new(:not_found, "group not found")}

        {:ok, %{rows: rows}} ->
          {:ok, %{group_type: type, group_type_index: i, group_key: key, properties: props(rows)}}

        {:error, e} ->
          {:error, Error.ch_unavailable(__MODULE__, e)}
      end
    end
  end

  defp props(rows), do: Map.new(rows, fn [k, v] -> {k, json_value(v)} end)

  @doc "Paged group list (`Ket.Groups.Read.list/4`)."
  defdelegate list(env_id, project_id, type, opts), to: Read

  @doc "A group's users (`Ket.Groups.Read.users/5`)."
  defdelegate users(env_id, project_id, type, key, opts), to: Read

  @doc "A user's groups (`Ket.Groups.Read.of_user/4`)."
  defdelegate of_user(env_id, project_id, user_id, opts), to: Read

  @doc "A type's group property keys (`Ket.Groups.Read.property_definitions/4`)."
  defdelegate property_definitions(env_id, project_id, type, opts), to: Read

  @doc """
  Sets a type's `display_name` / `display_name_plural` (`attrs`, 1..64 chars; nil or "" clears). Returns
  `{:ok, old, new}`. An unknown type is created first (lowest free index; `group_type_limit` past 5), so
  public-key apps can define the types their events use.
  """
  @spec update_type(String.t(), String.t(), map) ::
          {:ok, struct(), struct()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update_type(project_id, name, attrs) do
    case Repo.one(from t in Type, where: t.project_id == ^project_id and t.name == ^name) do
      nil ->
        with {:ok, _} <- register(project_id, name), do: update_type(project_id, name, attrs)

      old ->
        changeset =
          old
          |> Ecto.Changeset.cast(attrs, [:display_name, :display_name_plural])
          |> Ecto.Changeset.validate_length(:display_name, min: 1, max: @max_name)
          |> Ecto.Changeset.validate_length(:display_name_plural, min: 1, max: @max_name)

        with {:ok, new} <- Repo.update(changeset), do: {:ok, old, new}
    end
  end

  @doc false
  def fetch_index(project_id, type) do
    case type_indexes(project_id) do
      %{^type => i} -> {:ok, i}
      _ -> {:error, Error.new(:not_found, "unknown group type")}
    end
  end

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp json_value(v) do
    case Jason.decode(v) do
      {:ok, term} -> term
      {:error, _} -> v
    end
  end
end
