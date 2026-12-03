defmodule Ket.Insights.Views do
  @moduledoc """
  Views (15 §5): the layout of a built-in page such as the Overview, kept as a `dashboards` row with a `view_key`.

  The layout a member sees is their personal row ?? the project's shared row ?? Ket's default
  (`Ket.Insights.Views.Defaults`). Saving writes the member's personal row or the shared row; tiles the saver may
  not see (`visible?` false) are put back at their previous positions, so nobody deletes what they cannot see.
  Saving the shared row also drops the saver's own personal row, so they see what they saved for everyone.
  Resetting removes a row: the layout falls back to the next one down. Permissions are the caller's (Ops) concern.
  A `band` view (`Defaults` `shape`) holds at most two rows of tiles.
  """

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Insights.{Dashboards, TileCache}
  alias Ket.Insights.Views.Defaults

  defmodule Open do
    @moduledoc false
    # when a view was last opened in an env (15 §5.8 warm-up)
    use Ecto.Schema

    @primary_key false
    schema "dashboard_view_opens" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :view_key, :string, primary_key: true
      field :project_id, Ket.ID.Type, prefix: "prj"
      field :opened_at, :utc_datetime_usec
    end
  end

  @type layout :: %{
          key: String.t(),
          source: :personal | :project | :default,
          row: Dashboards.t() | nil,
          project_row: Dashboards.t() | nil,
          default: map
        }

  @doc "Every view key."
  @spec keys() :: [String.t()]
  def keys, do: Defaults.keys()

  @doc "The layout of view `key` for `member_id` (nil: a caller without a member, it sees the shared layout)."
  @spec resolve(String.t(), term, String.t() | nil) :: {:ok, layout} | {:error, Error.t()}
  def resolve(project_id, key, member_id) do
    with {:ok, default} <- Defaults.fetch(key) do
      personal = member_id && Dashboards.view_row(project_id, key, member_id)
      project = Dashboards.view_row(project_id, key, nil)

      {source, row} =
        cond do
          personal -> {:personal, personal}
          project -> {:project, project}
          true -> {:default, nil}
        end

      {:ok, %{key: key, source: source, row: row, project_row: project, default: default}}
    end
  end

  @doc """
  Records that view `key` was opened in `env_id` now (the warm-up refreshes views opened in the last 7 days). At
  most one write per env, view and node every 2 minutes.
  """
  @spec opened(String.t(), String.t(), String.t()) :: :ok
  def opened(project_id, env_id, key) do
    if TileCache.claim({:opened, env_id, key}) do
      Repo.insert_all(
        Open,
        [%{env_id: env_id, view_key: key, project_id: project_id, opened_at: DateTime.utc_now()}],
        on_conflict: {:replace, [:opened_at]},
        conflict_target: [:env_id, :view_key]
      )
    end

    :ok
  end

  @doc "`{project_id, env_id, view_key}` of every view opened since `since`, by env and key."
  @spec opened_since(DateTime.t()) :: [{String.t(), String.t(), String.t()}]
  def opened_since(since),
    do:
      Repo.all(
        from o in Open,
          where: o.opened_at >= ^since,
          order_by: [o.env_id, o.view_key],
          select: {o.project_id, o.env_id, o.view_key}
      )

  @doc "The tiles and variables a layout shows."
  @spec content(layout) :: %{tiles: [map], variables: map}
  def content(%{row: nil, default: d}), do: %{tiles: d.tiles, variables: d.variables}
  def content(%{row: r}), do: %{tiles: r.tiles, variables: r.variables}

  @doc """
  Saves view `key` for `scope` (`:personal` with `member_id`, or `:project`): `attrs` `tiles` (required),
  `variables`, `base_version` and `expected_updated_at`. Returns the written row and the tiles it replaced.
  """
  @spec save(String.t(), String.t(), :personal | :project, String.t() | nil, map, (map -> boolean)) ::
          {:ok, Dashboards.t(), [map]} | {:error, Error.t()}
  def save(project_id, key, scope, member_id, attrs, visible?) do
    with :ok <- member(scope, member_id),
         {:ok, layout} <- resolve(project_id, key, member_id) do
      # what the saver started from in that scope: its own row, else the layout underneath
      base = if scope == :personal, do: layout.row, else: layout.project_row
      before = content(%{layout | row: base})

      attrs =
        attrs
        |> Map.update!(:tiles, &merge_hidden(stringify(&1), before.tiles, visible?))
        |> Map.put_new(:variables, before.variables)
        |> Map.put(:name, layout.default.name)
        |> Map.put_new(:base_version, (base && base.base_version) || layout.default.version)

      owner = if scope == :personal, do: member_id

      with {:ok, row} <- Dashboards.put_view(project_id, key, owner, attrs, member_id),
           :ok <- fits(layout.default, row.tiles),
           {:ok, _} <- drop_own(scope, project_id, key, member_id),
           do: {:ok, row, before.tiles}
    end
  end

  @doc "Removes the `scope` row of view `key`; returns the removed row (nil when there was none)."
  @spec reset(String.t(), String.t(), :personal | :project, String.t() | nil) ::
          {:ok, Dashboards.t() | nil} | {:error, Error.t()}
  def reset(project_id, key, scope, member_id) do
    with :ok <- member(scope, member_id),
         {:ok, _} <- Defaults.fetch(key),
         do: Dashboards.delete_view(project_id, key, if(scope == :personal, do: member_id))
  end

  @doc """
  `tiles` with the tiles of `old` that `visible?` rejects put back at their old index (in old order), unless
  `tiles` names them already.
  """
  @spec merge_hidden([map], [map], (map -> boolean)) :: [map]
  def merge_hidden(tiles, old, visible?) do
    ids = MapSet.new(tiles, & &1["id"])

    old
    |> Enum.with_index()
    |> Enum.reject(fn {t, _} -> visible?.(t) or MapSet.member?(ids, t["id"]) end)
    |> Enum.reduce(tiles, fn {t, i}, acc -> List.insert_at(acc, min(i, length(acc)), t) end)
  end

  # a band is at most two rows of the 12-column flow (15 §5.2); the caller's write transaction rolls the row back
  defp fits(%{shape: "band"}, tiles) do
    if rows(tiles) <= 2,
      do: :ok,
      else: {:error, Error.new(:invalid_input, "a band view holds at most 2 rows of tiles")}
  end

  defp fits(_default, _tiles), do: :ok

  @doc "How many rows `tiles` take in the 12-column flow: a tile that does not fit the current row starts one."
  @spec rows([map]) :: non_neg_integer()
  def rows(tiles) do
    {n, _} =
      Enum.reduce(tiles, {0, 12}, fn %{"w" => w}, {n, used} ->
        if used + w > 12, do: {n + 1, w}, else: {n, used + w}
      end)

    n
  end

  defp drop_own(:project, project_id, key, member_id) when is_binary(member_id),
    do: Dashboards.delete_view(project_id, key, member_id)

  defp drop_own(_scope, _project_id, _key, _member_id), do: {:ok, nil}

  defp member(:personal, nil),
    do: {:error, Error.new(:invalid_input, "a personal layout belongs to a member")}

  defp member(_scope, _member_id), do: :ok

  defp stringify(v), do: v |> Jason.encode!() |> Jason.decode!()
end
