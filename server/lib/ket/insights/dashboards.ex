defmodule Ket.Insights.Dashboards do
  @moduledoc """
  Saved dashboards (`dashboards`, `dsh_` ids, project level; 02 §10.9 "Tiles and views", §15 `dashboards.*`).

  A dashboard is a name, a description, an ordered list of `tiles` and dashboard-level `variables`. A tile is

      %{"id" => "t1a2b3c4", "type" => "insight" | "text" | "stat" | "view" | "query" | "widget" | "action" | "external",
        "insight_id" => "ins_…", "text" => "markdown", "query" => %{AST}, "widget" => "events.top",
        "config" => %{...}, "action" => %{...}, "lock" => %{"range" => "28d"}, "title" => "…", "w" => 1..12, "h" => 1..8, "viz" => %{...}}

  `insight` draws a saved insight; `stat` shows one number of it (a trend's total, a SQL result's first value);
  `view` is a SQL insight whose transform returns UiBlocks (until transforms run, the tile shows its untransformed
  table); `text` is markdown; `query` draws an inline insight AST or SQL insight (no saved insight); `widget` a built-in block of
  the closed catalog `Ket.Insights.Widgets` with its `config`; `action` a button that runs a script's job with a
  small form's values as its args (`Ket.Insights.Dashboards.Action`, Op `dashboards.run_action`); `external` a
  query on a `prometheus`, `loki` or `tempo` connector (12 §7.2), `config` `{connector, op, query, step?, limit?}`
  (`op`: `query_range`, `query`, `logs`, `search` or `trace`), drawn by the dashboard from `connectors.query` under
  the dashboard's range with `$__interval`, `$__range` and `${param}` interpolated. The observability tiles
  (`trace_stats`, `trace_list`, `log_volume`, `log_stream`, `metric`, `web_vitals`; 21 §7) hold their query in
  `config` (`Ket.Insights.ObsTiles`) and are drawn from Op `obs.tile`. `unsupported` (26 §19.2) is a panel of an
  imported Grafana dashboard Ket cannot run: `config` `{reason, construct?, language?, query?, tile?}` keeps its query
  and the tile type it becomes once the query is fixed. `lock` pins a tile's `range`/`interval` over the
  dashboard variables (15 §5.1). `w` is the width in twelfths of the grid, `h` the height in rows; the list order is
  the layout order. `variables` (`range`, `date_from`, `date_to`, `interval`, `filters`, `params`) apply to every
  tile: AST insights take the date range and interval, SQL insights get them as `{date_from}`/`{date_to}`/
  `{interval}`/`{filters}` and `params` as their declared params. `param_sources` (26 §16.2) says where a param's
  values come from: `krm_monitor` (the `$monitor` variable: monitor ids) or `krm_label` (values of a label of a KRM
  metric), `prom_label` and `loki_label` (values of `label`, of the series `query` selects) or `options` (a fixed
  list), with `multi` for several values joined as `a|b`.

  `grafana` (26 §19, #560) is set on a dashboard `Ket.Grafana.Import` made: `{"dashboard", "order", "panels", ...}`,
  the parts of the Grafana JSON Ket has no field for and the panels its tiles came from, so an export gives them back.

  Live boards (26 §16.2, #558): `live` streams the dashboard's `metric` (non-PromQL), `node_status` and
  `top_processes` tiles over `live_metrics.stream` every `live_step` seconds (1..60) over the last `live_window_s`
  seconds (300..21600); its other tiles refresh at their normal interval.

  Views (15 §5): a row with a `view_key` is a layout of a built-in page (the Overview), `owner_id` set for a
  member's personal variant; such rows are never listed or read as dashboards (`view_row/3`, `put_view/5`,
  `delete_view/3`; resolution in `Ket.Insights.Views`).

  Private dashboards (15 §5.1, #283): a row without `view_key` whose `owner_id` is set is its owner's alone;
  `get/3` and `page/2` with a `viewer` leave other members' private rows out. `sidebar`
  (`%{"pinned" => true, "position" => 3}`) pins a shared dashboard in everyone's sidebar (`pinned/1`, 15 §5.7);
  a row with an `owner_id` cannot be pinned.
  """
  use Ket.ID.Schema, prefix: "dsh"

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Insights.Dashboards.Action
  alias Ket.Insights.{ObsTiles, Saved, Widgets}

  @type t :: %__MODULE__{}

  @types ~w(insight text stat view query widget action external unsupported) ++ ObsTiles.types()
  @obs ObsTiles.types()
  @external_keys ~w(connector op query step limit)
  @external_ops ~w(query_range query logs search trace)
  @connector_name ~r/\A[a-z][a-z0-9_\-]{0,62}\z/
  @tile_keys ~w(id type insight_id text title w h viz query widget config lock action)
  @compared ~w(type insight_id text query widget config action)
  @variable_keys ~w(range date_from date_to interval filters params param_sources)
  @source_kinds ~w(krm_monitor krm_label prom_label loki_label options)
  @unsupported_keys ~w(reason construct language query tile)
  @intervals ~w(minute hour day week month year)
  @max_tiles 50
  @max_text 10_000
  @max_json 16_384
  @max_viz 4096

  schema "dashboards" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :description, :string
    field :tiles, Ket.Types.JSON, default: []
    field :variables, Ket.Types.JSON, default: %{}
    field :icon, Ket.Types.Icon
    field :created_by, :string
    field :view_key, :string
    field :owner_id, :string
    field :base_version, :integer
    field :sidebar, Ket.Types.JSON
    field :live, :boolean, default: false
    field :live_step, :integer, default: 5
    field :live_window_s, :integer, default: 900
    # up to megabytes (whole Grafana panels): read with grafana/1 only
    field :grafana, Ket.Types.JSON, load_in_query: false
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [
      :name,
      :description,
      :tiles,
      :variables,
      :icon,
      :sidebar,
      :owner_id,
      :live,
      :live_step,
      :live_window_s,
      :grafana
    ])
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 1000)
    |> validate_number(:live_step, greater_than_or_equal_to: 1, less_than_or_equal_to: 60)
    |> validate_number(:live_window_s,
      greater_than_or_equal_to: 300,
      less_than_or_equal_to: 21_600
    )
    |> validate_live_points()
    |> validate_pin()
  end

  # live_window_s / live_step: the points per series a live board holds (Op live_metrics.stream checks the same)
  defp validate_live_points(cs) do
    step = get_field(cs, :live_step) || 5
    window = get_field(cs, :live_window_s) || 900

    if div(window, step) > 1000,
      do: add_error(cs, :live_window_s, "is at most 1000 times live_step"),
      else: cs
  end

  # a pin shows the dashboard to everyone, a private row (or a personal view) is one member's
  defp validate_pin(cs) do
    if get_field(cs, :owner_id) && pinned?(get_field(cs, :sidebar)),
      do: add_error(cs, :sidebar, "a private dashboard cannot be pinned for everyone"),
      else: cs
  end

  defp pinned?(sidebar), do: is_map(sidebar) and sidebar["pinned"] == true

  @spec create(String.t(), map, String.t() | nil) :: {:ok, t} | {:error, Error.t()}
  def create(project_id, attrs, created_by) do
    with {:ok, attrs} <- checked(project_id, attrs) do
      %__MODULE__{project_id: project_id, created_by: created_by}
      |> changeset(attrs)
      |> Repo.insert()
      |> result()
    end
  end

  @doc """
  Changes name, description, tiles (the whole list) or variables; fields not in `attrs` are kept. With
  `expected_updated_at` (the `updated_at` the caller read) a dashboard changed since is refused with `:conflict`.
  """
  @spec update(String.t(), String.t(), map) :: {:ok, t} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    {expected, attrs} = Map.pop(attrs, :expected_updated_at)

    with {:ok, d} <- get_for_update(project_id, id),
         :ok <- unchanged(d, expected),
         {:ok, attrs} <- checked(project_id, attrs, d.tiles) do
      d |> changeset(attrs) |> Repo.update() |> result()
    end
  end

  @spec delete(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def delete(project_id, id) do
    with {:ok, d} <- get(project_id, id) do
      d |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
    end
  end

  @doc """
  Dashboard `id` as `viewer` (a member id, or nil for a caller without one) may read it: another member's private
  dashboard is `:not_found`.
  """
  @spec get(String.t(), String.t(), String.t() | nil) :: {:ok, t} | {:error, Error.t()}
  def get(project_id, id, viewer) do
    case get(project_id, id) do
      {:ok, %{owner_id: owner} = d} when is_nil(owner) or owner == viewer -> {:ok, d}
      {:ok, _} -> {:error, Error.new(:not_found, "dashboard not found")}
      err -> err
    end
  end

  @doc "Dashboard `id`, private or not (the system's read: report runs, share links)."
  @spec get(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def get(project_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(__schema__(:type, :id), id),
         %__MODULE__{} = d <- Repo.one(from d in live(project_id), where: d.id == ^id) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "dashboard not found")}
    end
  end

  @doc "What the import of a Grafana dashboard kept of it (`grafana`), nil for any other dashboard."
  @spec grafana(t) :: map | nil
  def grafana(%__MODULE__{id: id}),
    do: Repo.one(from d in __MODULE__, where: d.id == ^id, select: d.grafana)

  @doc """
  One page of the project's live dashboards, newest first, and their count (`Ket.Repo.Page.counted/4`): `opts`
  `limit`, `after`, `q` (name or description), `viewer` (the member whose private dashboards are listed too).
  """
  @spec page(String.t(), keyword()) ::
          {:ok, {[t], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(project_id, opts),
    do:
      project_id
      |> live()
      |> visible_to(opts[:viewer])
      |> Repo.Page.search([:name, :description], opts[:q])
      |> Repo.Page.counted([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])

  @doc "The shared dashboards pinned in the sidebar (15 §5.7), by `position` then name; at most 100."
  @spec pinned(String.t()) :: [t]
  def pinned(project_id) do
    # shortcut: pins are filtered here, not in SQL (the JSON column differs per dialect); fine for a few hundred
    # dashboards with a sidebar value, move to a column when projects pin far more
    from(d in live(project_id),
      where: is_nil(d.owner_id) and not is_nil(d.sidebar),
      limit: 1000
    )
    |> Repo.all()
    |> Enum.filter(&pinned?(&1.sidebar))
    |> Enum.sort_by(&{&1.sidebar["position"] || 0, &1.name})
    |> Enum.take(100)
  end

  defp visible_to(q, nil), do: from(d in q, where: is_nil(d.owner_id))

  defp visible_to(q, viewer),
    do: from(d in q, where: is_nil(d.owner_id) or d.owner_id == ^viewer)

  @doc "Appends a tile (or puts it at `index`); its id is generated when it has none."
  @spec add_tile(String.t(), String.t(), map, non_neg_integer() | nil) ::
          {:ok, t, map} | {:error, Error.t()}
  def add_tile(project_id, id, tile, index \\ nil) do
    with {:ok, d} <- get_for_update(project_id, id),
         at = min(index || length(d.tiles), length(d.tiles)),
         {:ok, d} <- update(project_id, id, %{tiles: List.insert_at(d.tiles, at, tile)}) do
      {:ok, d, Enum.at(d.tiles, at)}
    end
  end

  @spec remove_tile(String.t(), String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def remove_tile(project_id, id, tile_id) do
    with {:ok, d} <- get_for_update(project_id, id) do
      case Enum.split_with(d.tiles, &(&1["id"] == tile_id)) do
        {[], _} -> {:error, Error.new(:not_found, "tile #{tile_id} is not on the dashboard")}
        {_, rest} -> d |> changeset(%{tiles: rest}) |> Repo.update() |> result()
      end
    end
  end

  @doc """
  Reorders and resizes the tiles: `layout` is `[%{"id", "w", "h"}]` naming every tile once, in the new order
  (`w`/`h` optional: kept when left out).
  """
  @spec layout(String.t(), String.t(), [map]) :: {:ok, t} | {:error, Error.t()}
  def layout(project_id, id, layout) do
    with {:ok, d} <- get_for_update(project_id, id),
         {:ok, tiles} <- relayout(d.tiles, stringify(layout)) do
      update(project_id, id, %{tiles: tiles})
    end
  end

  @spec variables(String.t(), String.t(), map) :: {:ok, t} | {:error, Error.t()}
  def variables(project_id, id, vars), do: update(project_id, id, %{variables: vars})

  @doc "Turns live streaming on or off (26 §16.2); `step` (s) and `window_s` are kept when nil."
  @spec set_live(String.t(), String.t(), boolean(), pos_integer() | nil, pos_integer() | nil) ::
          {:ok, t} | {:error, Error.t()}
  def set_live(project_id, id, live, step, window_s) do
    attrs =
      Map.reject(%{live: live, live_step: step, live_window_s: window_s}, fn {_, v} ->
        is_nil(v)
      end)

    update(project_id, id, attrs)
  end

  # the read-modify-write helpers run inside the Op's write transaction: on Postgres the row lock makes concurrent
  # edits of one dashboard serialise instead of losing one (SQLite's IMMEDIATE write transaction already does)
  defp get_for_update(project_id, id) do
    with {:ok, d} <- get(project_id, id) do
      if Repo.dialect() == :postgres,
        do: {:ok, Repo.one!(from(x in __MODULE__, where: x.id == ^d.id, lock: "FOR UPDATE"))},
        else: {:ok, d}
    end
  end

  defp unchanged(_d, nil), do: :ok

  defp unchanged(d, %DateTime{} = at), do: unchanged(d, DateTime.to_iso8601(at))

  defp unchanged(d, expected) do
    case DateTime.from_iso8601(to_string(expected)) do
      {:ok, at, _} ->
        if DateTime.compare(at, d.updated_at) == :eq,
          do: :ok,
          else:
            {:error, Error.new(:conflict, "the dashboard changed since it was read; reload it")}

      _ ->
        bad("expected_updated_at is an ISO 8601 date-time")
    end
  end

  # dashboards proper: view rows are reached only through the view functions below
  defp live(project_id), do: from(d in rows(project_id), where: is_nil(d.view_key))

  defp rows(project_id),
    do: from(d in __MODULE__, where: d.project_id == ^project_id and is_nil(d.deleted_at))

  # ---- views (15 §5) ----

  @doc "The live row of view `key`: `owner_id`'s personal variant, or with nil the project's shared row; nil when none."
  @spec view_row(String.t(), String.t(), String.t() | nil) :: t | nil
  def view_row(project_id, key, owner_id), do: Repo.one(view_query(project_id, key, owner_id))

  @doc """
  Creates or replaces the row of view `key` for `owner_id` (nil: the project's shared row) with `attrs` `name`,
  `tiles`, `variables` and `base_version`. `expected_updated_at` (the row's `updated_at` last read) refuses a write
  over a newer change with `:conflict`. Tiles are checked as on any dashboard.
  """
  @spec put_view(String.t(), String.t(), String.t() | nil, map, String.t() | nil) ::
          {:ok, t} | {:error, Error.t()}
  def put_view(project_id, key, owner_id, attrs, created_by) do
    {expected, attrs} = Map.pop(attrs, :expected_updated_at)
    {base_version, attrs} = Map.pop(attrs, :base_version)
    q = view_query(project_id, key, owner_id)
    row = Repo.one(if Repo.dialect() == :postgres, do: from(d in q, lock: "FOR UPDATE"), else: q)

    with :ok <- if(row, do: unchanged(row, expected), else: :ok),
         {:ok, attrs} <- checked(project_id, attrs, (row && row.tiles) || []) do
      (row ||
         %__MODULE__{
           project_id: project_id,
           view_key: key,
           owner_id: owner_id,
           created_by: created_by
         })
      |> changeset(attrs)
      |> Ecto.Changeset.put_change(:base_version, base_version)
      |> Ecto.Changeset.unique_constraint(:view_key, name: :dashboards_view_key)
      |> Repo.insert_or_update()
      |> result()
    end
  end

  @doc "Removes the row of view `key` for `owner_id` (nil: the shared row); `{:ok, nil}` when there was none."
  @spec delete_view(String.t(), String.t(), String.t() | nil) ::
          {:ok, t | nil} | {:error, Error.t()}
  def delete_view(project_id, key, owner_id) do
    case view_row(project_id, key, owner_id) do
      nil -> {:ok, nil}
      d -> d |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
    end
  end

  @doc "Row `id` of view `key` for `owner_id` (nil: shared) that a reset removed; nil when there is none."
  @spec removed_view_row(String.t(), String.t(), String.t() | nil, String.t()) :: t | nil
  def removed_view_row(project_id, key, owner_id, id) do
    case Ecto.Type.cast(__schema__(:type, :id), id) do
      {:ok, id} when is_binary(id) ->
        Repo.one(
          from(d in __MODULE__,
            where:
              d.id == ^id and d.project_id == ^project_id and d.view_key == ^key and
                not is_nil(d.deleted_at)
          )
          |> owned_by(owner_id)
        )

      _ ->
        nil
    end
  end

  defp owned_by(q, nil), do: from(d in q, where: is_nil(d.owner_id))
  defp owned_by(q, owner_id), do: from(d in q, where: d.owner_id == ^owner_id)

  defp view_query(project_id, key, nil),
    do: from(d in rows(project_id), where: d.view_key == ^key and is_nil(d.owner_id))

  defp view_query(project_id, key, owner_id),
    do: from(d in rows(project_id), where: d.view_key == ^key and d.owner_id == ^owner_id)

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # ---- checks ----

  defp checked(project_id, attrs, current \\ []) do
    with {:ok, attrs} <- checked_tiles(project_id, attrs, current),
         {:ok, attrs} <- checked_sidebar(attrs) do
      checked_variables(attrs)
    end
  end

  defp checked_sidebar(%{sidebar: nil} = attrs), do: {:ok, attrs}

  defp checked_sidebar(%{sidebar: s} = attrs) when is_map(s) do
    s = stringify(s)

    if map_size(Map.drop(s, ~w(pinned position))) == 0 and is_boolean(Map.get(s, "pinned", false)) and
         span?(s["position"], 999),
       # an unpinned row stores nil, so `pinned/1` reads only pinned rows
       do: {:ok, %{attrs | sidebar: if(s["pinned"] == true, do: s)}},
       else: bad(~s(sidebar is {"pinned": true|false, "position"?: 1..999}))
  end

  defp checked_sidebar(%{sidebar: _}), do: bad("sidebar is an object or null")
  defp checked_sidebar(attrs), do: {:ok, attrs}

  defp checked_tiles(project_id, %{tiles: tiles} = attrs, current) when is_list(tiles) do
    if length(tiles) > @max_tiles do
      bad("a dashboard has at most #{@max_tiles} tiles")
    else
      with {:ok, tiles} <-
             each_tile(project_id, stringify(tiles), Map.new(current, &{&1["id"], &1})),
           do: {:ok, %{attrs | tiles: tiles}}
    end
  end

  defp checked_tiles(_project_id, %{tiles: _}, _current), do: bad("tiles is a list")

  defp checked_tiles(_project_id, attrs, _current), do: {:ok, attrs}

  defp each_tile(project_id, tiles, taken) do
    tiles
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn t, {:ok, acc, seen} ->
      case tile(project_id, t, taken, seen) do
        {:ok, t} -> {:cont, {:ok, [t | acc], MapSet.put(seen, t["id"])}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, tiles, _} -> {:ok, Enum.reverse(tiles)}
      err -> err
    end
  end

  @doc "Whether `tile` could be saved on a dashboard of the project."
  @spec check_tile(String.t(), map()) :: :ok | {:error, Error.t()}
  def check_tile(project_id, tile) do
    with {:ok, _} <- tile(project_id, tile, %{}, MapSet.new()), do: :ok
  end

  defp tile(project_id, t, taken, seen) when is_map(t) do
    t =
      t
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> Map.put_new("type", "insight")
      |> Map.put_new_lazy("id", fn -> new_id(taken, seen) end)

    with :ok <- tile_shape(t),
         :ok <- unique(t["id"], seen),
         :ok <- tile_target(project_id, t, taken[t["id"]]) do
      {:ok, Map.merge(%{"w" => default_w(t["type"]), "h" => default_h(t["type"])}, t)}
    end
  end

  defp tile(_project_id, _t, _taken, _seen), do: bad("a tile is an object")

  defp tile_shape(t) do
    cond do
      map_size(Map.drop(t, @tile_keys)) > 0 ->
        bad("a tile takes #{Enum.join(@tile_keys, ", ")}")

      t["type"] not in @types ->
        bad("tile type is one of #{Enum.join(@types, ", ")}")

      not (is_binary(t["id"]) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,32}\z/, t["id"])) ->
        bad("a tile id is 1 to 32 letters, digits, - or _")

      not lock?(t["lock"]) ->
        bad(~s(tile lock is {"range"?: "28d", "interval"?: "hour"}))

      true ->
        tile_fields(t)
    end
  end

  defp tile_fields(t) do
    cond do
      not span?(t["w"], 12) or not span?(t["h"], 8) ->
        bad("tile w is 1..12 and h is 1..8")

      not optional_string?(t["title"], 200) ->
        bad("a tile title is a string of at most 200 characters")

      not (is_nil(t["viz"]) or is_map(t["viz"])) ->
        bad("tile viz is an object")

      t["viz"] && byte_size(Jason.encode!(t["viz"])) > @max_viz ->
        bad("tile viz is at most #{@max_viz} bytes")

      true ->
        :ok
    end
  end

  defp lock?(nil), do: true

  defp lock?(%{} = l),
    do:
      map_size(Map.drop(l, ~w(range interval))) == 0 and optional_string?(l["range"], 40) and
        l["interval"] in [nil | @intervals]

  defp lock?(_), do: false

  defp span?(nil, _max), do: true
  defp span?(n, max), do: is_integer(n) and n in 1..max

  defp optional_string?(nil, _max), do: true
  defp optional_string?(s, max), do: is_binary(s) and String.length(s) <= max

  defp unique(id, seen),
    do: if(MapSet.member?(seen, id), do: bad("tile id #{id} is used twice"), else: :ok)

  # a tile kept as it was is not checked again (its insight may be gone since: the tile then shows that)
  defp tile_target(project_id, t, old) do
    if old && Map.take(old, @compared) == Map.take(t, @compared),
      do: :ok,
      else: target(project_id, t)
  end

  defp target(_project_id, %{"type" => "text"} = t) do
    if is_binary(t["text"]) and byte_size(t["text"]) <= @max_text and
         not Map.has_key?(t, "insight_id"),
       do: :ok,
       else: bad("a text tile has text (markdown, at most #{@max_text} bytes) and no insight_id")
  end

  defp target(_project_id, %{"type" => "widget"} = t) do
    if Enum.any?(~w(insight_id text query), &Map.has_key?(t, &1)),
      do:
        bad("a widget tile names a widget (and its config) and has no insight_id, text or query"),
      else: Widgets.check(t["widget"], Map.get(t, "config", %{}))
  end

  defp target(_project_id, %{"type" => "action"} = t) do
    if Enum.any?(~w(insight_id text query widget config), &Map.has_key?(t, &1)),
      do: bad("an action tile holds an action and no insight_id, text, query, widget or config"),
      else: Action.check(t["action"])
  end

  defp target(_project_id, %{"type" => "external"} = t) do
    if Enum.any?(~w(insight_id text query widget action), &Map.has_key?(t, &1)),
      do:
        bad(
          "an external tile holds a connector query (config) and no insight_id, text, query, widget or action"
        ),
      else: external_config(t["config"])
  end

  defp target(_project_id, %{"type" => type} = t) when type in @obs do
    if Enum.any?(~w(insight_id text query widget action), &Map.has_key?(t, &1)),
      do:
        bad(
          "an #{type} tile holds its query in config and no insight_id, text, query, widget or action"
        ),
      else: ObsTiles.check(type, Map.get(t, "config", %{}))
  end

  defp target(_project_id, %{"type" => "unsupported"} = t) do
    c = t["config"]

    if is_map(c) and map_size(Map.drop(c, @unsupported_keys)) == 0 and
         is_binary(c["reason"]) and Enum.all?(Map.values(c), &is_binary/1) and
         byte_size(Jason.encode!(c)) <= @max_json and
         not Enum.any?(~w(insight_id text query widget action), &Map.has_key?(t, &1)),
       do: :ok,
       else:
         bad(
           "an unsupported tile's config is {reason, construct?, language?, query?, tile?}, strings of at most #{@max_json} bytes together"
         )
  end

  defp target(_project_id, %{"type" => "query"} = t) do
    cond do
      Enum.any?(~w(insight_id text widget config), &Map.has_key?(t, &1)) ->
        bad("a query tile holds an insight query (query) and no insight_id, text or widget")

      not is_map(t["query"]) or byte_size(Jason.encode!(t["query"])) > @max_json ->
        bad("a query tile holds an insight query object of at most #{@max_json} bytes")

      true ->
        # an AST, or a SQL insight (`"kind": "sql"`, checked as a saved one, 15 §5.1)
        with {:ok, _} <- Saved.check_query(t["query"]), do: :ok
    end
  end

  defp target(project_id, t) do
    with true <-
           is_binary(t["insight_id"]) and not Map.has_key?(t, "text") and
             not Map.has_key?(t, "action"),
         {:ok, i} <- Saved.get(project_id, t["insight_id"]) do
      if t["type"] == "view" and i.query["kind"] != "sql",
        do: bad("a view tile shows a SQL insight"),
        else: :ok
    else
      false -> bad("an #{t["type"]} tile names a saved insight (insight_id) and has no text")
      {:error, _} -> bad("insight #{t["insight_id"]} is not a saved insight of this project")
    end
  end

  defp external_config(c) when is_map(c) do
    checks = [
      {map_size(Map.drop(c, @external_keys)) == 0,
       "an external tile's config is {connector, op, query, step?, limit?}"},
      {is_binary(c["connector"]) and c["connector"] =~ @connector_name,
       "an external tile names a prometheus, loki or tempo connector (config.connector)"},
      {c["op"] in @external_ops,
       "an external tile's config.op is one of #{Enum.join(@external_ops, ", ")}"},
      {is_binary(c["query"]) and byte_size(c["query"]) in 1..@max_json,
       "an external tile's config.query is a string of at most #{@max_json} bytes"},
      {external_step?(c["step"]),
       "an external tile's config.step is seconds (1..86400) or a duration like 1m"},
      {is_nil(c["limit"]) or (is_integer(c["limit"]) and c["limit"] in 1..5000),
       "an external tile's config.limit is 1..5000"}
    ]

    case Enum.find(checks, fn {ok, _} -> not ok end) do
      nil -> :ok
      {_, message} -> bad(message)
    end
  end

  defp external_config(_c),
    do: bad("an external tile's config is {connector, op, query, step?, limit?}")

  defp external_step?(nil), do: true
  defp external_step?(n) when is_number(n), do: n > 0 and n <= 86_400
  defp external_step?(s) when is_binary(s), do: s =~ ~r/\A\d{1,5}(ms|s|m|h|d)\z/
  defp external_step?(_), do: false

  defp default_w(t) when t in @obs, do: t |> ObsTiles.size() |> elem(0)
  defp default_w("widget"), do: 12
  defp default_w(t) when t in ["stat", "action"], do: 3
  defp default_w(_), do: 6
  defp default_h(t) when t in @obs, do: t |> ObsTiles.size() |> elem(1)
  defp default_h("stat"), do: 1
  defp default_h("action"), do: 2
  defp default_h("text"), do: 2
  defp default_h(_), do: 3

  defp new_id(taken, seen) do
    id = "t" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    if Map.has_key?(taken, id) or MapSet.member?(seen, id), do: new_id(taken, seen), else: id
  end

  defp relayout(tiles, layout) when is_list(layout) do
    by_id = Map.new(tiles, &{&1["id"], &1})
    ids = Enum.map(layout, &(is_map(&1) && &1["id"]))

    cond do
      not Enum.all?(layout, &(is_map(&1) and map_size(Map.drop(&1, ~w(id w h))) == 0)) ->
        bad("a layout entry is {id, w, h}")

      Enum.sort(ids) != Enum.sort(Map.keys(by_id)) ->
        bad("the layout names every tile of the dashboard once")

      true ->
        {:ok, Enum.map(layout, &Map.merge(by_id[&1["id"]], Map.take(&1, ~w(w h))))}
    end
  end

  defp relayout(_tiles, _layout), do: bad("layout is a list")

  defp checked_variables(%{variables: vars} = attrs) when is_map(vars) do
    vars = stringify(vars)

    cond do
      map_size(Map.drop(vars, @variable_keys)) > 0 ->
        bad("dashboard variables are #{Enum.join(@variable_keys, ", ")}")

      byte_size(Jason.encode!(vars)) > @max_json ->
        bad("dashboard variables are at most #{@max_json} bytes")

      true ->
        with :ok <- variable_values(vars),
             do: {:ok, %{attrs | variables: Map.reject(vars, fn {_, v} -> is_nil(v) end)}}
    end
  end

  defp checked_variables(%{variables: _}), do: bad("variables is an object")
  defp checked_variables(attrs), do: {:ok, attrs}

  defp variable_values(vars) do
    cond do
      Enum.any?(~w(range date_from date_to), &(not optional_string?(vars[&1], 40))) ->
        bad("range, date_from and date_to are strings")

      vars["interval"] not in [nil | @intervals] ->
        bad("interval is one of #{Enum.join(@intervals, ", ")}")

      not (is_nil(vars["filters"]) or is_list(vars["filters"])) ->
        bad("filters is a list")

      not (is_nil(vars["params"]) or is_map(vars["params"])) ->
        bad("params is an object")

      true ->
        param_sources(vars["param_sources"])
    end
  end

  # 26 §16.2: where a param's values come from: `krm_monitor` (the env's monitors, ids) or `krm_label` (values of
  # `label` of `metric` from krm_series); `multi` joins several values as `a|b`
  defp param_sources(nil), do: :ok

  defp param_sources(%{} = sources) when map_size(sources) <= 20 do
    if Enum.all?(sources, fn {name, src} -> param_name?(name) and param_source?(src) end),
      do: :ok,
      else:
        bad(
          ~s(param_sources maps a param to {"kind": "krm_monitor" | "krm_label" | "prom_label" | "loki_label" | "options", "metric"?, "label"?, "query"?, "options"?, "multi"?, "title"?})
        )
  end

  defp param_sources(_), do: bad("param_sources is an object of at most 20 params")

  defp param_name?(n), do: Regex.match?(~r/\A\w{1,64}\z/, n)

  defp param_source?(%{"kind" => kind} = src) when kind in @source_kinds do
    map_size(Map.drop(src, ~w(kind metric label multi title query options))) == 0 and
      src["multi"] in [nil, true, false] and
      (src["title"] == nil or (is_binary(src["title"]) and String.length(src["title"]) <= 64)) and
      source_of?(kind, src)
  end

  defp param_source?(_src), do: false

  defp source_of?("krm_monitor", _src), do: true

  defp source_of?("krm_label", src),
    do: label_name?(src["metric"]) and label_name?(src["label"])

  defp source_of?("options", src),
    do:
      is_list(src["options"]) and length(src["options"]) <= 200 and
        Enum.all?(src["options"], &(is_binary(&1) and byte_size(&1) <= 256))

  defp source_of?(_label, src),
    do: label_name?(src["label"]) and optional_string?(src["query"], 4096)

  defp label_name?(s), do: is_binary(s) and byte_size(s) in 1..256

  defp stringify(v), do: v |> Jason.encode!() |> Jason.decode!()

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
