defmodule Ket.Ops.Insights.Insight do
  @moduledoc false
  # the saved insight (`ins_`) and the shared input fields of `insights.create/update/delete/get/list/run`
  require OpenApiSpex
  alias Ket.Insights.Saved
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  @doc false
  # R-19 `resource_key`: the name of the saved insight `input.id` names (nil when there is none)
  def name_of(input, target) do
    case Saved.get(target.project_id, input.id) do
      {:ok, i} -> i.name
      _ -> nil
    end
  end

  OpenApiSpex.schema(%{
    title: "Insight",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`ins_` id"},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      query: %Schema{type: :object, description: "insight AST or SQL insight"},
      view_name: %Schema{type: :string, nullable: true},
      icon: Icon.schema(),
      created_by: %Schema{type: :string, nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [:id, :project_id, :name, :description, :query, :view_name, :icon, :created_by]

  @doc false
  def render(i),
    do:
      i |> Map.take(@fields) |> Map.merge(%{created_at: i.inserted_at, updated_at: i.updated_at})

  @doc false
  def query_schema,
    do: %Schema{
      type: :object,
      description: """
      an insight AST (as insights.query takes it, without env_id) or a SQL insight {"kind": "sql", "dialect":
      "ketql"|"clickhouse", "query": "SELECT …", "params": {name: {type, default}}, "viz": {...}, "transform":
      {"name"}, "builder": {...}} (builder: the sql.build state the query came from; kept while it prints the
      query, else re-derived with sql.unbuild or dropped). An AST's optional "viz": {"type":
      line|area|bar|stacked|number|table, or for trends the share vizzes pie|donut|treemap|bar_list (each series and breakdown value's total, "limit" top N, rest as "Other")
      and gauge (the first total; "min", "max", "target", "bands": [{"to", "tone": good|warn|bad}])}
      """
    }

  @doc false
  def view_name_schema,
    do: %Schema{
      type: :string,
      nullable: true,
      maxLength: 63,
      description: "SQL insights: also a saved view KetQL queries can read by this name"
    }
end

defmodule Ket.Ops.Insights.Create do
  @moduledoc "Op `insights.create` (02 §15)."

  alias Ket.Insights.Saved
  alias Ket.Ops.Icon
  alias Ket.Ops.Insights.Insight
  alias Ket.Ops.Otel.Common, as: OtelCommon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Insights.Insight

    OpenApiSpex.schema(%{
      title: "InsightsCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        query: Insight.query_schema(),
        view_name: Insight.view_name_schema(),
        icon: Icon.input()
      },
      required: [:project_id, :name, :query],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "insights.create",
    summary: "Save an insight",
    description: """
    Saves an insight of the project: an insight AST (trends, funnel, retention, ...) or a SQL insight (KetQL or
    raw ClickHouse SQL with declared params and a visualization, 02 §10.9). A SQL insight with `view_name` is also
    a saved SQL view: KetQL queries of every environment of the project can read it by name (`FROM view_name`).
    Run it with insights.run.
    """,
    permission: "insights:write",
    resource_key: {:insight, :name},
    scope: :project,
    input: Input,
    output: Insight,
    http: {:post, "/api/v1/projects/:project_id/insights"},
    risk: :write,
    toolset: :insights,
    core: true,
    undo: {:inverse, "insights.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Active users",
          view_name: "active_users",
          query: %{
            kind: "sql",
            query:
              "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
          }
        },
        output: %{
          id: "ins_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Active users",
          description: nil,
          query: %{
            kind: "sql",
            query:
              "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
          },
          view_name: "active_users",
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "a saved SQL view"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         :ok <- OtelCommon.check_insight(input.query),
         attrs = input |> Ket.Op.params() |> Map.drop([:project_id, :icon]) |> Map.merge(icon),
         {:ok, i} <- Saved.create(project_id, attrs, actor.id) do
      {:ok, Insight.render(i), %{name: [nil, i.name], view_name: [nil, i.view_name]}}
    end
  end
end

defmodule Ket.Ops.Insights.Update do
  @moduledoc "Op `insights.update` (02 §15)."

  alias Ket.Insights.Saved
  alias Ket.Ops.Icon
  alias Ket.Ops.Insights.Insight
  alias Ket.Ops.Otel.Common, as: OtelCommon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Insights.Insight

    OpenApiSpex.schema(%{
      title: "InsightsUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`ins_` id"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        query: Insight.query_schema(),
        view_name: Insight.view_name_schema(),
        icon: Icon.input()
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "insights.update",
    summary: "Update a saved insight",
    description: """
    Changes a saved insight's name, description, icon (null removes it), query or view_name; fields not passed are
    kept (`view_name: ""` removes the view).
    """,
    permission: "insights:write",
    resource_key: {:insight, {Ket.Ops.Insights.Insight, :name_of}},
    scope: :project,
    input: Input,
    output: Insight,
    http: {:patch, "/api/v1/projects/:project_id/insights/:id"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "ins_01h455vb4pex5vsknk084sn02q",
          name: "Active users (30d)"
        },
        output: %{
          id: "ins_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Active users (30d)",
          description: nil,
          query: %{
            kind: "sql",
            query:
              "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
          },
          view_name: "active_users",
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "rename"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    project_id = opts[:target].project_id

    with {:ok, icon} <- Icon.attrs(input, opts),
         :ok <- OtelCommon.check_insight(input.query),
         attrs =
           input |> Ket.Op.params() |> Map.drop([:project_id, :id, :icon]) |> Map.merge(icon),
         {:ok, old} <- Saved.get(project_id, input.id),
         :ok <- renamable(actor, input.name, opts[:target]),
         {:ok, i} <- Saved.update(project_id, input.id, attrs) do
      {:ok, Insight.render(i),
       Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(i, k)]} end)}
    end
  end

  # R-19: a key matched to some names cannot rename an insight out of its reach
  defp renamable(_actor, nil, _target), do: :ok

  defp renamable(actor, name, target) do
    if Ket.Authz.key_allowed?(actor, "insights:write", target, {"insight", name}),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "the key's grants do not cover name #{name}")}
  end
end

defmodule Ket.Ops.Insights.Delete do
  @moduledoc "Op `insights.delete` (02 §15)."

  alias Ket.Insights.Saved
  alias Ket.Ops.Insights.Insight
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsDeleteInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`ins_` id"}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "insights.delete",
    summary: "Delete a saved insight",
    description: """
    Deletes a saved insight; a saved SQL view goes with it, so KetQL queries naming it fail afterwards.
    """,
    permission: "insights:write",
    resource_key: {:insight, {Ket.Ops.Insights.Insight, :name_of}},
    scope: :project,
    input: Input,
    output: Insight,
    http: {:delete, "/api/v1/projects/:project_id/insights/:id"},
    risk: :destructive,
    toolset: :insights,
    undo: :soft_delete,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "ins_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "ins_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Active users",
          description: nil,
          query: %{
            kind: "sql",
            query:
              "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
          },
          view_name: "active_users",
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Saved.delete(opts[:target].project_id, input.id),
         do: {:ok, Insight.render(i), %{deleted_at: [nil, i.deleted_at]}}
  end
end

defmodule Ket.Ops.Insights.Get do
  @moduledoc "Op `insights.get` (02 §15)."

  alias Ket.Insights.Saved
  alias Ket.Ops.Insights.{Delete, Insight}

  use Ket.Op,
    name: "insights.get",
    summary: "Get a saved insight",
    description: "Returns one saved insight of the project with its query.",
    permission: "insights:read",
    resource_key: {:insight, {Ket.Ops.Insights.Insight, :name_of}},
    scope: :project,
    input: Delete.Input,
    output: Insight,
    http: {:get, "/api/v1/projects/:project_id/insights/:id"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "ins_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "ins_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Active users",
          description: nil,
          query: %{
            kind: "sql",
            query:
              "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
          },
          view_name: "active_users",
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "one insight"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Saved.get(opts[:target].project_id, input.id), do: {:ok, Insight.render(i)}
  end
end

defmodule Ket.Ops.Insights.List do
  @moduledoc "Op `insights.list` (02 §15)."

  alias Ket.Insights.Saved
  alias Ket.Ops.Insights.Insight
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "InsightsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name, description or view name"), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          kind: %Schema{
            type: :string,
            maxLength: 32,
            description: "only this kind (sql, trends, ...)"
          }
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsListOutput",
      type: :object,
      properties: %{
        insights: %Schema{type: :array, items: Insight},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "insights.list",
    summary: "List saved insights",
    description: """
    Lists the project's saved insights, newest first; `kind` narrows to one kind (`sql` for saved queries), `q`
    searches name, description and view name, `total` counts the matches. With `limit` it pages (pass `next` as
    `after`); without, it returns every match.
    """,
    permission: "insights:read",
    resource_key: {:insight, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/insights"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", kind: "sql"},
        output: %{
          insights: [
            %{
              id: "ins_01h455vb4pex5vsknk084sn02q",
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              name: "Active users",
              description: nil,
              query: %{
                kind: "sql",
                query:
                  "SELECT DISTINCT user_id FROM events WHERE timestamp >= now() - INTERVAL 30 DAY"
              },
              view_name: "active_users",
              created_by: "mem_01h455vb4pex5vsknk084sn02q",
              created_at: "2026-03-01T10:00:00.000Z",
              updated_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil,
          total: 1
        },
        note: "saved queries"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    insights =
      opts[:target].project_id
      |> Saved.list(input.kind)
      # R-19: a key whose grants match insight names sees only those
      |> then(
        &Ket.Authz.filter_keys(actor, "insights:read", opts[:target], "insight", &1, fn i ->
          i.name
        end)
      )
      |> Enum.filter(&Ket.Repo.Page.matches?(input.q, [&1.name, &1.description, &1.view_name]))

    with {:ok, {page, next}} <- page(insights, input) do
      {:ok, %{insights: Enum.map(page, &Insight.render/1), next: next, total: length(insights)}}
    end
  end

  # without `limit` every match (the callers that predate paging); with it, newest first by a keyset cursor
  defp page(insights, %{limit: nil, after: nil}), do: {:ok, {insights, nil}}

  defp page(insights, input),
    do: Ket.Repo.Page.list(insights, &[-micros(&1.inserted_at), &1.id], input.limit, input.after)

  defp micros(%DateTime{} = t), do: DateTime.to_unix(t, :microsecond)
  defp micros(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> micros()
end

defmodule Ket.Ops.Insights.Run do
  @moduledoc "Op `insights.run`: runs a saved insight in one environment (kind `sql` through `sql.query`)."

  alias Ket.{Authz, Error, Insights, Tenancy}
  alias Ket.Insights.{Saved, SQL, TimeHeatmap}
  alias Ket.Integrations.Imports
  alias Ket.Ops.Annotations.Include
  alias Ket.Ops.Insights.Query
  alias Ket.Ops.Peering.Calls
  alias Ket.Ops.SQL.Common
  alias Ket.Otel.Metrics
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Include

    OpenApiSpex.schema(%{
      title: "InsightsRunInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`ins_` id"},
        params: %Schema{
          type: :object,
          additionalProperties: true,
          description: "SQL insights: values of the declared params (defaults otherwise)"
        },
        variables: %Schema{
          type: :object,
          additionalProperties: true,
          description: "SQL insights: {date_from}, {date_to}, {interval}, {filters}"
        },
        refresh: %Schema{type: :boolean},
        include: Include.schema()
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "insights.run",
    summary: "Run a saved insight",
    description: """
    Runs a saved insight in this environment and returns its result: an insight AST as insights.query does, a SQL
    insight as sql.query does (as the environment's ClickHouse user; it also needs sql:read), with its declared
    params (`params` overrides their defaults) and dashboard `variables`, an `otel_metric` insight as
    otel_metrics.query does (it also needs analytics:read) over `variables` date_from/date_to (default the last 24
    hours), a `krm_metric` insight as krm_metrics.query does (same permission and window), an `ad_spend` insight as ad_spend.query does (it also needs ad_spend:read; default its range, else 30
    days). Cached like the direct calls.
    """,
    permission: "insights:read",
    resource_key: {:insight, {Ket.Ops.Insights.Insight, :name_of}},
    scope: :environment,
    input: Input,
    output: Query.Output,
    http: {:post, "/api/v1/environments/:env_id/insights/:id/run"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "ins_01h455vb4pex5vsknk084sn02q"},
        output: %{
          kind: "trends",
          interval: "day",
          timezone: "UTC",
          series: [%{label: "view", data: [120, 132], labels: ["2026-03-01", "2026-03-02"]}],
          formula: nil,
          compare: nil,
          meta: %{query_ms: 42, rows_read: 10_000, cached: false}
        },
        note: "run with its defaults"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, i} <- Saved.get(t.project_id, input.id) do
      result =
        case i.query do
          %{"kind" => "sql"} = q -> run_sql(actor, q, input, opts)
          %{"kind" => "otel_metric"} = q -> run_metric(actor, q, input, opts)
          %{"kind" => "krm_metric"} = q -> run_krm(actor, q, input, opts)
          %{"kind" => "ad_spend"} = q -> run_spend(actor, q, input, opts)
          # an AST insight's `viz` is the dashboard's display options, not part of the AST
          q -> run_ast(actor, Map.delete(q, "viz"), input.refresh, opts)
        end

      # 22 §20: the project's and this insight's annotations over its range
      {from, to} = Include.range_of(input.variables, i.query["date_range"])

      Include.attach(result, input.include, t.project_id, %{
        env_id: t.env_id,
        insight_ids: [i.id],
        from: from,
        to: to
      })
    end
  end

  defp run_sql(actor, q, input, opts) do
    with :ok <- sql_allowed(actor, opts[:target]) do
      defaults = for {k, %{} = spec} <- q["params"] || %{}, into: %{}, do: {k, spec["default"]}

      sql = %{
        query: q["query"],
        dialect: q["dialect"],
        params: Map.merge(defaults, input.params || %{}),
        variables: input.variables || %{}
      }

      res =
        SQL.run(
          sql,
          Common.run_opts(actor, opts) ++ [cache: if(input.refresh, do: :refresh, else: true)]
        )

      actor
      |> Common.audit(opts, "insights.run", sql, res)
      |> heatmap(q["viz"])
    end
  end

  # 12 §6.4: an OpenTelemetry metric insight reads otel_metrics through Ket.Otel.Metrics
  @range_s %{
    "1h" => 3600,
    "24h" => 86_400,
    "7d" => 604_800,
    "30d" => 2_592_000,
    "90d" => 7_776_000
  }

  defp run_metric(actor, q, input, opts) do
    if Authz.can?(actor, "analytics:read", opts[:target]) do
      vars = input.variables || %{}
      to = moment(vars["date_to"], :to) || DateTime.utc_now()
      # the saved range (default a day) when the caller gives no date_from
      from =
        moment(vars["date_from"], :from) ||
          DateTime.add(to, -Map.get(@range_s, q["range"], 86_400))

      spec =
        q
        |> Map.take(~w(name aggregation group_by filters interval))
        |> Map.merge(%{"from" => from, "to" => to})

      Metrics.query(opts[:target].env_id, spec, Keyword.take(opts, [:conn, :database]))
    else
      {:error, Error.new(:forbidden, "a metric insight needs analytics:read")}
    end
  end

  # 26 §15.1: a KRM metric insight reads KRM series through Ket.Krm.Metrics, in the trends shape
  defp run_krm(actor, q, input, opts) do
    if Authz.can?(actor, "analytics:read", opts[:target]) do
      vars = input.variables || %{}
      to = moment(vars["date_to"], :to) || DateTime.utc_now()

      from =
        moment(vars["date_from"], :from) || DateTime.add(to, -Ket.Krm.Metrics.range_s(q["range"]))

      Ket.Krm.Metrics.insight(
        opts[:target].env_id,
        q,
        {from, to},
        Keyword.take(opts, [:conn, :database])
      )
    else
      {:error, Error.new(:forbidden, "a KRM metric insight needs analytics:read")}
    end
  end

  # 22 §10.3: an ad spend insight reads raw spend (Ket.AdSpend.query/2) by day and dimension
  defp run_spend(actor, q, input, opts) do
    if Authz.can?(actor, "ad_spend:read", opts[:target]) do
      vars = input.variables || %{}
      to = moment(vars["date_to"], :to) || DateTime.utc_now()
      days = div(Map.get(@range_s, q["range"] || "30d"), 86_400)
      from = moment(vars["date_from"], :from) || DateTime.add(to, -days * 86_400)

      spec = %{
        from: DateTime.to_date(from),
        # a date `to` ends at the next midnight: its own day is the last one
        to: to |> DateTime.add(-1) |> DateTime.to_date(),
        group_by: q["group_by"] || ["date"],
        sources: q["sources"] || []
      }

      with {:ok, rows} <- Ket.AdSpend.query(opts[:target], spec), do: {:ok, %{rows: rows}}
    else
      {:error, Error.new(:forbidden, "an ad spend insight needs ad_spend:read")}
    end
  end

  # a date or a datetime; a date `to` ends with its day
  defp moment(s, edge) when is_binary(s) do
    case {DateTime.from_iso8601(s), Date.from_iso8601(s)} do
      {{:ok, t, _}, _} -> t
      {_, {:ok, d}} when edge == :to -> DateTime.new!(Date.add(d, 1), ~T[00:00:00])
      {_, {:ok, d}} -> DateTime.new!(d, ~T[00:00:00])
      _ -> nil
    end
  end

  defp moment(_s, _edge), do: nil

  # 15 §3.8: a SQL insight drawn as a time heatmap also gets the heatmap shape, totals and summary
  defp heatmap({:ok, %{columns: _, rows: _} = r}, %{"type" => "time_heatmap"} = viz),
    do: {:ok, Map.put(r, :time_heatmap, TimeHeatmap.from_sql(r, viz))}

  defp heatmap(res, _viz), do: res

  defp sql_allowed(actor, target) do
    if Authz.can?(actor, "sql:read", target),
      do: Common.rows_allowed(actor, target),
      else: {:error, Error.new(:forbidden, "a SQL insight needs sql:read")}
  end

  @doc false
  # also `shares.view` (08 §2.14): a stored AST run in the target environment; `refresh` skips the cache read
  # `Ket.Peering`: a source on another Ket instance
  def run_ast(actor, q, refresh, opts) do
    case q["source"] || q[:source] do
      "peer:" <> _ = peer -> Calls.insight(actor, peer, q, opts)
      source -> run_here(actor, q, source, refresh, opts)
    end
  end

  defp run_here(actor, q, source, refresh, opts) do
    t = opts[:target]

    Insights.run(
      q,
      Keyword.merge(Keyword.take(opts, [:conn, :executor]),
        cache: if(refresh, do: :refresh, else: true),
        config_version: t.env.config_version,
        env_id: t.env_id,
        timezone: Tenancy.get_project(t.project_id).timezone,
        group_types: Ket.Groups.type_indexes(t.project_id),
        database: Query.database(),
        request_id: actor.request_id,
        # same as `insights.query`; the AST's `auto_sampling: false` still opts out
        auto_sample: true
      )
      |> Keyword.merge(Imports.query_opts(t, source))
    )
  end
end
