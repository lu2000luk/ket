defmodule Ket.Backups.Restore.Filter do
  @moduledoc """
  Partial restore by scope (13 §8.3): which rows, analytics rows and objects of a wider backup (an instance backup
  restored into one org, project or environment) belong to the restore scope. The rule is the backup's own scope
  rule (`Ket.Backups.Tables`): a row belongs when its `env_id` is an environment of the scope, its `project_id` a
  project of it or its `org_id` the org, by the columns the table has; `via` tables follow their parent's kept
  rows; instance-level tables are left out.

  The scope's projects and environments, and the parent keys `via` tables need, are learned from the backup itself
  in a first read (`learn/3`, the restore's verify pass), since a parent may come after its child in the stream
  (`members` before `memberships`).
  """

  alias Ket.Backups.Tables

  @levels [{"env_id", :env}, {"project_id", :project}, {"org_id", :org}]

  @type t :: %{
          kind: :org | :project | :env,
          scope: map,
          sets: %{org: MapSet.t(), project: MapSet.t(), env: MapSet.t()},
          projects: %{binary => binary},
          envs: %{binary => binary},
          via: %{{String.t(), String.t()} => MapSet.t()}
        }

  @doc "A filter for restore scope `scope` (`%{kind, org_id, project_id, env_id}`, prefixed ids)."
  @spec new(map) :: t
  def new(scope) do
    %{
      kind: scope.kind,
      scope: scope,
      sets: %{
        org: set(scope.kind == :org, scope.org_id),
        project: set(scope.kind == :project, scope[:project_id]),
        env: set(scope.kind == :env, scope[:env_id])
      },
      projects: %{},
      envs: %{},
      via: %{}
    }
  end

  defp set(true, id) when is_binary(id), do: MapSet.new([raw(id)])
  defp set(_, _), do: MapSet.new()

  # the {parent, column} pairs `via` tables (and the secret values of a parent level) read
  defp parents do
    vias = for {_t, {:via, _col, parent, pcol}} <- Tables.classes(), do: {parent, pcol}
    Enum.uniq([{"secrets", "id"} | vias])
  end

  @doc """
  Learns from one read event of the backup (`Ket.Backups.Format.reduce/4`): the scope's projects and environments
  and the kept keys of every `via` parent. Feed every event, in order.
  """
  @spec learn(tuple, t) :: t
  def learn({:rows, %{"source" => "app_db", "table" => table, "columns" => cols}, rows}, f) do
    names = Enum.map(cols, & &1["name"])
    f = learn_tree(f, table, names, rows)
    wanted = for {^table, pcol} <- parents(), do: pcol

    if wanted == [] do
      f
    else
      kept = Enum.filter(rows, &keep_row?(f, table, names, &1))

      Enum.reduce(wanted, f, &add_via(&2, table, &1, column(names, kept, &1)))
    end
  end

  def learn(_event, f), do: f

  defp column(names, rows, col) do
    i = Enum.find_index(names, &(&1 == col))
    if i, do: Enum.map(rows, &raw(Enum.at(&1, i))), else: []
  end

  defp add_via(f, table, pcol, values),
    do:
      update_in(
        f,
        [:via, Access.key({table, pcol}, MapSet.new())],
        &MapSet.union(&1, MapSet.new(values))
      )

  # projects of an org and environments of a project or org in the restore scope
  defp learn_tree(%{kind: kind} = f, "projects", names, rows) when kind == :org do
    {id, org} = {idx(names, "id"), idx(names, "org_id")}

    Enum.reduce(rows, f, fn row, f ->
      if MapSet.member?(f.sets.org, raw(Enum.at(row, org))),
        do: update_in(f.sets.project, &MapSet.put(&1, raw(Enum.at(row, id)))),
        else: f
    end)
  end

  defp learn_tree(%{kind: kind} = f, "environments", names, rows) when kind in [:org, :project] do
    {id, project} = {idx(names, "id"), idx(names, "project_id")}

    Enum.reduce(rows, f, fn row, f ->
      if MapSet.member?(f.sets.project, raw(Enum.at(row, project))),
        do: update_in(f.sets.env, &MapSet.put(&1, raw(Enum.at(row, id)))),
        else: f
    end)
  end

  defp learn_tree(f, _table, _names, _rows), do: f

  @doc "Whether app-DB `row` of `table` (columns `names`) belongs to the restore scope."
  @spec keep_row?(t, String.t(), [String.t()], list) :: boolean
  def keep_row?(f, table, names, row) do
    case Tables.class(table) do
      :instance ->
        false

      {:excluded, _} ->
        false

      {:self, level} ->
        in?(f, level, value(names, row, "id")) or level_match?(f, names, row)

      {:via, col, parent, pcol} ->
        MapSet.member?(Map.get(f.via, {parent, pcol}, MapSet.new()), raw(value(names, row, col)))

      nil ->
        false

      _ ->
        level_match?(f, names, row) or also?(f, table, names, row)
    end
  end

  defp level_match?(f, names, row),
    do:
      Enum.any?(@levels, fn {col, level} ->
        col in names and in?(f, level, value(names, row, col))
      end)

  # org- and project-level secret values (env_id NULL) of the scope's secrets
  defp also?(f, "secret_values", names, row) do
    value(names, row, "env_id") == nil and
      MapSet.member?(
        Map.get(f.via, {"secrets", "id"}, MapSet.new()),
        raw(value(names, row, "secret_id"))
      )
  end

  defp also?(_f, _table, _names, _row), do: false

  defp in?(_f, _level, nil), do: false
  defp in?(f, level, v), do: MapSet.member?(f.sets[level], raw(v))

  @doc "Whether an analytics row (columns `names`) belongs to the scope: its `env_id`; tables without it do not."
  @spec keep_analytics?(t, [String.t()], list) :: boolean
  def keep_analytics?(f, names, row) do
    case idx(names, "env_id") do
      nil -> false
      i -> in?(f, :env, Enum.at(row, i))
    end
  end

  @doc """
  Whether storage key `key` belongs to the scope: keys under an environment (`<org>/<project>/<env>/…`) of it, the
  git objects of its projects, and the content-addressed script objects.
  """
  @spec keep_object?(t, String.t()) :: boolean
  def keep_object?(f, key) do
    case String.split(key, "/", parts: 4) do
      ["git-objects", project | _] -> MapSet.member?(f.sets.project, id_raw(project))
      ["ui", project | _] -> MapSet.member?(f.sets.project, id_raw(project))
      [kind | _] when kind in ["script-bundles", "script-sources", "script-sourcemaps"] -> true
      [org, project, env | _] -> object_scope?(f, org, project, env)
      _ -> false
    end
  end

  defp object_scope?(%{kind: :org} = f, org, _project, _env),
    do: MapSet.member?(f.sets.org, id_raw(org))

  defp object_scope?(%{kind: :project} = f, _org, project, _env),
    do: MapSet.member?(f.sets.project, id_raw(project))

  defp object_scope?(f, _org, _project, env), do: MapSet.member?(f.sets.env, id_raw(env))

  @doc "The raw ids of the scope's environments (the analytics delete of a `replace`)."
  @spec env_ids(t) :: [binary]
  def env_ids(f), do: MapSet.to_list(f.sets.env)

  defp id_raw(text) do
    case Ket.ID.decode(text) do
      {:ok, {_prefix, raw}} -> raw
      _ -> nil
    end
  end

  defp idx(names, name), do: Enum.find_index(names, &(&1 == name))

  defp value(names, row, col) do
    case idx(names, col) do
      nil -> nil
      i -> Enum.at(row, i)
    end
  end

  @doc "A stored id (`{:blob, bin}`, 16 raw bytes, a UUID or a prefixed id) as its 16 raw bytes; other values as given."
  @spec raw(term) :: term
  def raw({:blob, bin}), do: bin
  def raw(<<_::128>> = bin), do: bin

  def raw(<<_::binary-36>> = text) do
    case Ecto.UUID.dump(text) do
      {:ok, bin} -> bin
      :error -> text
    end
  end

  def raw(text) when is_binary(text) do
    case Ket.ID.decode(text) do
      {:ok, {_prefix, bin}} -> bin
      _ -> text
    end
  end

  def raw(v), do: v
end
