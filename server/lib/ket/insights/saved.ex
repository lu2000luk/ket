defmodule Ket.Insights.Saved do
  @moduledoc """
  Saved insights (`insights`, `ins_` ids, project level; 02 §10.9, §15 `insights.create/update/delete/get/list`).
  `query` is an insight AST (`trends`, `funnel`, ...; checked with `Ket.Query.Ast.cast/1`), an OpenTelemetry metric
  (`%{"kind" => "otel_metric", "name", "aggregation", "group_by", "filters", "interval", "range", "viz"}`, run by
  `Ket.Otel.Metrics`, #237), a KRM metric (`%{"kind" => "krm_metric", "metric", "monitors", "filters", "group_by",
  "group_agg", "aggregation", "interval", "range", "viz"}`, run by `Ket.Krm.Metrics`, 26 §15.1), raw ad spend (`%{"kind" => "ad_spend", "group_by", "sources", "range", "viz"}`, run
  by `Ket.AdSpend.query/2`, 22 §10.3) or a SQL insight:

      %{"kind" => "sql", "dialect" => "ketql" | "clickhouse", "query" => "SELECT …",
        "params" => %{name => %{"type", "default"}}, "viz" => %{...}, "transform" => %{"name"}}

  A SQL insight with `view_name` is also a saved SQL view: KetQL queries of the project that name it get it as a
  leading CTE (`Ket.Insights.SQL`), so a team defines `active_users` once and reads `FROM active_users`. View names
  are lower-case identifiers, unique among the project's live insights, and never a `ket_sql` view name; a view is
  KetQL. `transform` is stored for the transform scripts of §10.9, which need script deploys and do not run yet;
  `viz` is stored for the dashboard. An AST insight may carry `viz` too (an object with the dashboard's display
  options, e.g. `%{"type" => "bar"}`): it is stored, left out of the AST check and dropped before the insight runs.
  """
  use Ket.ID.Schema, prefix: "ins"

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Query.{Ast, Builder, KetQL}

  @type t :: %__MODULE__{}

  @view_name ~r/\A[a-z_][a-z0-9_]{0,62}\z/
  # KetQL sugar roots (a CTE of that name turns the sugar off) and SQL keywords: a view named so breaks queries
  @reserved_views ~w(user person session groups properties all and any anti array as asc asof between by case
    cross cube desc distinct else end except exists false fill final first format from full global group having ilike
    in inner intersect interval into is join last left like limit not null nulls offset on or order outer over
    prewhere qualify right rollup sample select semi settings then ties to top totals true union using when where
    window with)
  @sql_keys ~w(kind dialect query params viz transform builder)
  @metric_keys ~w(kind name aggregation group_by filters interval range viz)
  @spend_keys ~w(kind group_by sources range viz)
  # Ket.AdSpend.Store.dims/0 (Ket.AdSpend sits above this context)
  @spend_dims ~w(platform source campaign ad_group ad date)

  schema "insights" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :description, :string
    field :query, Ket.Types.JSON
    field :view_name, :string
    field :icon, Ket.Types.Icon
    field :created_by, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(i, attrs) do
    i
    |> cast(attrs, [:name, :description, :query, :view_name, :icon])
    |> validate_required([:name, :query])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 1000)
    # a racing create or update with the same name: a conflict, not a 500
    |> unique_constraint(:view_name, name: :insights_project_id_view_name_index)
  end

  @spec create(String.t(), map, String.t() | nil) :: {:ok, t} | {:error, Error.t()}
  def create(project_id, attrs, created_by) do
    with {:ok, attrs} <- checked(project_id, nil, attrs) do
      %__MODULE__{project_id: project_id, created_by: created_by}
      |> changeset(attrs)
      |> Repo.insert()
      |> result()
    end
  end

  @spec update(String.t(), String.t(), map) :: {:ok, t} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    with {:ok, i} <- get(project_id, id),
         {:ok, attrs} <-
           checked(project_id, i, Map.merge(%{query: i.query, view_name: i.view_name}, attrs)) do
      i |> changeset(attrs) |> Repo.update() |> result()
    end
  end

  @spec delete(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def delete(project_id, id) do
    with {:ok, i} <- get(project_id, id) do
      i |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
    end
  end

  @spec get(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def get(project_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(__schema__(:type, :id), id),
         %__MODULE__{} = i <- Repo.one(from i in live(project_id), where: i.id == ^id) do
      {:ok, i}
    else
      _ -> {:error, Error.new(:not_found, "insight not found")}
    end
  end

  @doc "Live insights of the project, newest first; `kind` narrows to one kind (`sql`, `trends`, ...)."
  @spec list(String.t(), String.t() | nil) :: [t]
  def list(project_id, kind \\ nil) do
    project_id
    |> live()
    |> then(&from(i in &1, order_by: [desc: i.inserted_at, desc: i.id]))
    |> Repo.all()
    |> Enum.filter(&(kind == nil or &1.query["kind"] == kind))
  end

  @doc "The project's saved SQL views for `Ket.Insights.SQL` (`[%{name, query}]`)."
  @spec views(String.t()) :: [%{name: String.t(), query: String.t()}]
  def views(project_id) do
    Repo.all(
      from i in live(project_id),
        where: not is_nil(i.view_name),
        select: %{name: i.view_name, query: i.query}
    )
    |> Enum.map(&%{name: &1.name, query: &1.query["query"]})
  end

  defp live(project_id),
    do: from(i in __MODULE__, where: i.project_id == ^project_id and is_nil(i.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # ---- checks ----

  defp checked(project_id, current, attrs) do
    attrs = if attrs[:view_name] == "", do: Map.put(attrs, :view_name, nil), else: attrs

    with {:ok, q} <- query(attrs[:query]),
         :ok <- view(project_id, current, q, attrs[:view_name]) do
      {:ok, Map.put(attrs, :query, q)}
    end
  end

  @doc "Checks an insight query (an AST or a SQL insight, as `query` of a saved insight); the normalised query."
  @spec check_query(term) :: {:ok, map} | {:error, Error.t()}
  def check_query(q), do: query(q)

  defp query(q) when is_map(q) do
    q = q |> Jason.encode!() |> Jason.decode!()

    case q do
      %{"kind" => "sql"} -> sql_query(q)
      %{"kind" => "otel_metric"} -> metric_query(q)
      %{"kind" => "krm_metric"} -> krm_query(q)
      %{"kind" => "ad_spend"} -> spend_query(q)
      _ -> ast_query(q)
    end
  end

  defp query(_), do: bad("query must be an object")

  defp ast_query(q) do
    if is_map(Map.get(q, "viz", %{})),
      do: with({:ok, _} <- Ast.cast(Map.delete(q, "viz")), do: {:ok, q}),
      else: bad("viz is an object")
  end

  # 22 §10.3: raw ad spend by day and dimension; the window comes from where it runs
  defp spend_query(q) do
    checks = [
      {map_size(Map.drop(q, @spend_keys)) == 0,
       "an ad spend insight takes #{Enum.join(@spend_keys, ", ")}"},
      {opt?(q["viz"], &is_map/1), "viz is an object"},
      {opt?(q["range"], &(&1 in ~w(7d 30d 90d))), "range is 7d, 30d or 90d"},
      {opt?(q["group_by"], &list_of?(&1, fn d -> d in @spend_dims end)),
       "group_by is a list of #{Enum.join(@spend_dims, ", ")}"},
      {opt?(q["sources"], &list_of?(&1, fn id -> is_binary(id) end)),
       "sources is a list of source ids"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, q}
      {_, msg} -> bad(msg)
    end
  end

  defp opt?(nil, _check), do: true
  defp opt?(v, check), do: check.(v)

  defp list_of?(l, check), do: is_list(l) and Enum.all?(l, check)

  # 26 §15.1: one KRM metric (`Ket.Krm.Metrics.query/3`); the rest is checked by the insights.create / update Ops
  # with `Ket.Krm.Metrics.check_insight/1` (Ket.Krm sits above this context, as Ket.Otel does)
  defp krm_query(q) do
    cond do
      not (is_nil(q["viz"]) or is_map(q["viz"])) ->
        bad("viz is an object")

      not (is_binary(q["metric"]) and byte_size(q["metric"]) in 1..255) ->
        bad("metric is the metric name")

      true ->
        {:ok, q}
    end
  end

  # 12 §6.4: one OpenTelemetry metric (`Ket.Otel.Metrics.query/3`); the window comes from where it runs
  defp metric_query(q) do
    cond do
      map_size(Map.drop(q, @metric_keys)) > 0 ->
        bad("a metric insight takes #{Enum.join(@metric_keys, ", ")}")

      not (is_nil(q["viz"]) or is_map(q["viz"])) ->
        bad("viz is an object")

      not (is_nil(q["range"]) or q["range"] in ~w(1h 24h 7d 30d 90d)) ->
        bad("range is 1h, 24h, 7d, 30d or 90d")

      not (is_binary(q["name"]) and byte_size(q["name"]) in 1..255) ->
        bad("name is the metric name")

      # the rest (aggregation, group_by, filters, interval) is checked by the insights.create / update Ops with
      # `Ket.Otel.Metrics.check/1`: Ket.Otel sits above this context (Ket.Otel -> Ket.Compliance -> Ket.Insights)
      true ->
        {:ok, q}
    end
  end

  defp sql_query(q) do
    cond do
      map_size(Map.drop(q, @sql_keys)) > 0 ->
        bad("a SQL insight takes #{Enum.join(@sql_keys, ", ")}")

      not (is_binary(q["query"]) and byte_size(q["query"]) in 1..65_536) ->
        bad("a SQL insight needs a query of at most 65536 bytes")

      Map.get(q, "dialect", "ketql") not in ["ketql", "clickhouse", "duckdb"] ->
        bad("dialect is ketql, clickhouse or duckdb")

      Enum.any?(~w(params viz transform), &(Map.has_key?(q, &1) and not is_map(q[&1]))) ->
        bad("params, viz and transform are objects")

      true ->
        with {:ok, _} <-
               KetQL.translate(q["query"],
                 dialect: Map.get(q, "dialect", "ketql"),
                 params: defaults(q),
                 variables: stub_vars()
               ),
             do: builder_state(Map.put_new(q, "dialect", "ketql"))
    end
  end

  # 15 §7.4: the query text is authoritative; a stored builder state is kept when it prints that text, else the
  # text's own state replaces it, or it is dropped when the query has no builder form
  defp builder_state(%{"builder" => nil} = q), do: {:ok, Map.delete(q, "builder")}

  defp builder_state(%{"builder" => b} = q) do
    with {:ok, state} <- Builder.cast(b) do
      text = String.trim(q["query"])

      cond do
        q["dialect"] != "ketql" -> {:ok, Map.delete(q, "builder")}
        Builder.build(state) == {:ok, text} -> {:ok, Map.put(q, "builder", state)}
        true -> {:ok, rederive(q, text)}
      end
    end
  end

  defp builder_state(q), do: {:ok, q}

  defp rederive(q, text) do
    case Builder.unbuild(text) do
      {:ok, state} -> Map.put(q, "builder", state)
      {:error, _} -> Map.delete(q, "builder")
    end
  end

  # a saved query is checked for shape only: declared params get their defaults, dashboard variables a stand-in
  defp defaults(q) do
    for {k, %{} = spec} <- q["params"] || %{}, into: %{}, do: {k, Map.get(spec, "default", "")}
  end

  defp stub_vars,
    do: %{date_from: "2026-01-01", date_to: "2026-01-02", interval: "day", filters: [], tz: "UTC"}

  defp view(_project_id, _current, _q, nil), do: :ok

  defp view(project_id, current, q, name) do
    cond do
      not (is_binary(name) and Regex.match?(@view_name, name)) ->
        bad("view_name is a lower-case identifier of at most 63 characters")

      name in KetQL.views() ->
        bad("view_name #{name} is a built-in view")

      name in @reserved_views ->
        bad("view_name #{name} is a KetQL or SQL reserved word")

      q["kind"] != "sql" or q["dialect"] != "ketql" ->
        bad("a saved view is a KetQL SQL insight")

      taken?(project_id, current, name) ->
        {:error, Error.new(:conflict, "view_name #{name} is taken")}

      true ->
        :ok
    end
  end

  defp taken?(project_id, current, name) do
    q = from i in live(project_id), where: i.view_name == ^name
    q = if current, do: from(i in q, where: i.id != ^current.id), else: q
    Repo.exists?(q)
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
