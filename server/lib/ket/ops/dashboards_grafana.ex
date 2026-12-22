defmodule Ket.Ops.Dashboards.GrafanaShape do
  @moduledoc false
  # what the Grafana export and import Ops share (26 §19, #560)
  alias Ket.{Error, Ops}
  alias Ket.Grafana.Import
  alias Ket.Insights.Dashboards
  alias Ket.Obs.{LogQL, PromQL}
  alias OpenApiSpex.Schema

  @values_window_s 86_400

  @doc false
  def env_schema,
    do: %Schema{
      type: :string,
      description:
        "Environment id (`env_...`) of the project: the one whose data the queries read"
    }

  @doc false
  def source,
    do: %{
      json: %Schema{
        type: :object,
        additionalProperties: true,
        description: "the dashboard's JSON as Grafana exports it (classic model)"
      },
      url: %Schema{
        type: :string,
        maxLength: 2000,
        description:
          "instead of json: where to fetch it, e.g. https://grafana.com/grafana/dashboards/1860-node-exporter-full/"
      },
      datasources: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string, enum: Import.mappings()},
        description:
          "per data source key of the preview: prometheus, loki or tempo (Ket's metrics, logs or traces answer " <>
            "its queries), ket (panels over insights.frame) or skip; default: by the source's type"
      }
    }

  @doc false
  # the environment as a target; one of another project is not found
  def env(%{project_id: project_id}, env_id) do
    case Ops.resolve(:environment, %{env_id: env_id}) do
      {:ok, %{project_id: ^project_id} = t} -> {:ok, t}
      _ -> {:error, Error.new(:invalid_input, "env_id is not an environment of the project")}
    end
  end

  @doc false
  def json(%{json: json, url: nil}) when is_map(json),
    do: {:ok, json |> Jason.encode!() |> Jason.decode!()}

  def json(%{json: nil, url: url}) when is_binary(url), do: Import.fetch(url)
  def json(_), do: {:error, Error.new(:invalid_input, "pass json or url, one of them")}

  @doc false
  def plan(actor, input, json, target, opts) do
    Import.plan(json,
      datasources: Map.new(input.datasources || %{}, fn {k, v} -> {to_string(k), v} end),
      values: values(actor, target, opts),
      check: &Dashboards.check_tile(target.project_id, &1)
    )
  end

  # the current values of a variable (its first one, a repeat's copies); none for a caller who may not read them
  defp values(actor, target, opts) do
    if Ket.Authz.can?(actor, "analytics:read", target) do
      now = DateTime.utc_now()
      window = %{from: DateTime.add(now, -@values_window_s), to: now}
      read = Keyword.take(opts, [:conn, :database]) ++ mask(actor, target, opts)

      fn kind, query, label ->
        kind |> values(target.env_id, query, label, window, read) |> found()
      end
    else
      fn _, _, _ -> [] end
    end
  end

  defp found({:ok, values}), do: values
  defp found(_error), do: []

  defp values("loki_label", env, q, label, window, read),
    do: LogQL.label_values(env, label, %{query: q, window: window}, read)

  defp values(_prom, env, q, label, window, read),
    do: PromQL.label_values(env, label, if(q == "", do: [], else: [q]), window, read)

  defp mask(actor, target, opts) do
    if Ket.Authz.can?(actor, "pii:read", target),
      do: [mask_pii: false],
      else: [mask_pii: true, masked_keys: opts[:mask_pii] || MapSet.new()]
  end
end

defmodule Ket.Ops.Dashboards.ExportGrafana do
  @moduledoc "Op `dashboards.export_grafana` (26 §19.1, #560)."

  alias Ket.Grafana.Export
  alias Ket.Ops.Dashboards.{Dashboard, GrafanaShape}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, GrafanaShape}

    OpenApiSpex.schema(%{
      title: "DashboardsExportGrafanaInput",
      type: :object,
      properties: %{
        project_id: Dashboard.project_schema(),
        id: Dashboard.id_schema(),
        env_id: GrafanaShape.env_schema(),
        datasource: %Schema{
          type: :string,
          enum: ["inputs", "provisioned"],
          default: "inputs",
          description:
            "inputs: Grafana asks for the data sources when it imports the file; provisioned: the uids of " <>
              "grafana_dashboards.provision_datasources"
        },
        target_plugin: %Schema{
          type: :string,
          enum: ["infinity", "ket"],
          default: "infinity",
          description: "what insight panels use: the Infinity plugin or Ket's own Grafana plugin"
        }
      },
      required: [:project_id, :id, :env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DashboardsExportGrafanaOutput",
      type: :object,
      properties: %{
        dashboard: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the Grafana dashboard JSON"
        },
        filename: %Schema{type: :string},
        notes: %Schema{
          type: :array,
          description: "what a panel does not carry over from its tile",
          items: %Schema{
            type: :object,
            properties: %{
              tile_id: %Schema{type: :string},
              title: %Schema{type: :string},
              note: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "dashboards.export_grafana",
    summary: "Export a dashboard as Grafana JSON",
    description: """
    Returns a dashboard as a Grafana dashboard: metric, log and trace tiles as panels with PromQL, LogQL and TraceQL
    over Ket's Prometheus, Loki and Tempo endpoints, insights as Infinity panels that call insights.frame (or the Ket
    plugin's, `target_plugin`), params as template variables. `datasource: inputs` makes Grafana ask for the data
    sources on import. A dashboard imported from Grafana gets its original panels back where its tiles did not
    change. `notes` lists what has no Grafana form. dashboards.import_grafana reads the file back.
    """,
    permission: "insights:read",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.Dashboard, :name_of}},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/dashboards/:id/grafana"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          dashboard: %{
            "title" => "API",
            "schemaVersion" => 39,
            "panels" => [
              %{
                "id" => 1,
                "type" => "timeseries",
                "title" => "Requests",
                "gridPos" => %{"x" => 0, "y" => 0, "w" => 12, "h" => 8},
                "targets" => [
                  %{
                    "refId" => "A",
                    "datasource" => %{"type" => "prometheus", "uid" => "${DS_KET_PROMETHEUS}"},
                    "expr" =>
                      "sum by (service_name) (rate(http_requests_total[$__rate_interval]))"
                  }
                ]
              }
            ]
          },
          filename: "api.json",
          notes: []
        },
        note: "one PromQL tile, shortened"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, target} <- GrafanaShape.env(opts[:target], input.env_id),
         {:ok, d} <- Dashboard.fetch(actor, target.project_id, input.id) do
      # tiles the caller may not see are not exported either (15 §5.3)
      shown = Dashboard.render(d, actor, opts[:target]).tiles

      Export.run(
        %{d | tiles: shown},
        target,
        [
          datasource: if(input.datasource == "provisioned", do: :provisioned, else: :inputs),
          target_plugin: if(input.target_plugin == "ket", do: :ket, else: :infinity)
        ] ++ Keyword.take(opts, [:conn, :database])
      )
    end
  end
end

defmodule Ket.Ops.Dashboards.ImportGrafanaPreview do
  @moduledoc "Op `dashboards.import_grafana_preview` (26 §19.2, #560)."

  alias Ket.Grafana.Import
  alias Ket.Ops.Dashboards.GrafanaShape
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, GrafanaShape}

    OpenApiSpex.schema(%{
      title: "DashboardsImportGrafanaPreviewInput",
      type: :object,
      properties:
        Map.merge(GrafanaShape.source(), %{
          project_id: Dashboard.project_schema(),
          env_id: GrafanaShape.env_schema()
        }),
      required: [:project_id, :env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.Dashboard

    OpenApiSpex.schema(%{
      title: "DashboardsImportGrafanaPreviewOutput",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        datasources: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string, description: "what `datasources` maps"},
              name: %Schema{type: :string},
              type: %Schema{type: :string, nullable: true, description: "Grafana's plugin id"},
              panels: %Schema{type: :integer},
              mapping: %Schema{type: :string, enum: Import.mappings()}
            }
          }
        },
        tiles: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string, description: "what `skip` of the import names"},
              section: %Schema{type: :string, nullable: true, description: "the row it is in"},
              panel_type: %Schema{type: :string},
              title: %Schema{type: :string, nullable: true},
              status: %Schema{
                type: :string,
                enum: ["ok", "approximate", "unsupported", "text"],
                description:
                  "approximate: shown, not all of it; unsupported: the query is outside Ket's subset, the tile " <>
                    "keeps it; text: kept as a note"
              },
              notes: %Schema{type: :array, items: %Schema{type: :string}},
              construct: %Schema{
                type: :string,
                nullable: true,
                description: "unsupported: what Ket lacks"
              },
              tile: Dashboard.tile_schema()
            }
          }
        },
        variables: %Schema{type: :object, additionalProperties: true},
        warnings: %Schema{type: :array, items: %Schema{type: :string}},
        max_tiles: %Schema{type: :integer, description: "how many tiles one dashboard holds"}
      }
    })
  end

  @tile %{
    key: "g2",
    section: "CPU",
    panel_type: "timeseries",
    title: "CPU busy",
    status: "ok",
    notes: [],
    construct: nil,
    tile: %{
      "id" => "g2",
      "type" => "metric",
      "title" => "CPU busy",
      "config" => %{
        "promql" => "avg by (instance) (rate(node_cpu_seconds_total[$__rate_interval]))"
      },
      "viz" => %{"mode" => "line", "unit" => "percentunit"},
      "w" => 6,
      "h" => 3
    }
  }

  @doc false
  def example_tile, do: @tile

  use Ket.Op,
    name: "dashboards.import_grafana_preview",
    summary: "Preview the import of a Grafana dashboard",
    description: """
    Reads a Grafana dashboard's JSON (`json`, or `url`: a grafana.com dashboard page or any address that answers the
    JSON) and returns the tiles dashboards.import_grafana would make, without writing: each with a status (ok,
    approximate, unsupported, text) and notes, the data sources to map, the variables and warnings. Queries keep
    their text and run on Ket's own metrics, logs and traces. Repeated panels are made once per current value of
    their variable in `env_id`. More tiles than `max_tiles` need some left out (`skip` of the import).
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/dashboards/grafana/preview"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          url: "https://grafana.com/grafana/dashboards/1860-node-exporter-full/"
        },
        output: %{
          name: "Node Exporter Full",
          datasources: [
            %{
              key: "ds_prometheus",
              name: "Datasource",
              type: "prometheus",
              panels: 1,
              mapping: "prometheus"
            }
          ],
          tiles: [@tile],
          variables: %{"range" => "24h", "params" => %{"node" => "web-1"}},
          warnings: [],
          max_tiles: 50
        },
        note: "a dashboard of grafana.com, shortened"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, target} <- GrafanaShape.env(opts[:target], input.env_id),
         {:ok, json} <- GrafanaShape.json(input),
         {:ok, p} <- GrafanaShape.plan(actor, input, json, target, opts) do
      {:ok,
       p
       |> Map.take([:name, :datasources, :variables, :warnings])
       |> Map.merge(%{
         tiles:
           Enum.map(
             p.tiles,
             &Map.take(&1, [
               :key,
               :section,
               :panel_type,
               :title,
               :status,
               :notes,
               :construct,
               :tile
             ])
           ),
         max_tiles: 50
       })}
    end
  end
end

defmodule Ket.Ops.Dashboards.ImportGrafana do
  @moduledoc "Op `dashboards.import_grafana` (26 §19.2, #560)."

  alias Ket.Grafana.Import
  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.{Dashboard, GrafanaShape, ImportGrafanaPreview}
  alias Ket.Ops.Icon
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Dashboards.{Dashboard, GrafanaShape}

    OpenApiSpex.schema(%{
      title: "DashboardsImportGrafanaInput",
      type: :object,
      properties:
        Map.merge(GrafanaShape.source(), %{
          project_id: Dashboard.project_schema(),
          env_id: GrafanaShape.env_schema(),
          skip: %Schema{
            type: :array,
            maxItems: 1000,
            items: %Schema{type: :string, maxLength: 64},
            description: "keys of the preview's tiles to leave out"
          },
          name: %Schema{
            type: :string,
            maxLength: 200,
            description: "the dashboard's name (default: Grafana's title)"
          },
          icon: Icon.input(),
          private: Dashboard.private_schema()
        }),
      required: [:project_id, :env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dashboards.import_grafana",
    summary: "Import a Grafana dashboard",
    description: """
    Creates a dashboard from a Grafana dashboard's JSON (`json` or `url`; see dashboards.import_grafana_preview for
    what each panel becomes): its panels as tiles whose PromQL, LogQL and TraceQL run on Ket's own data, rows as
    headings, template variables as params. Panels Ket cannot run stay as unsupported tiles with their query, other
    panel types as notes, and dashboards.export_grafana gives the original panels back. `skip` leaves tiles out: a
    dashboard holds at most 50.
    """,
    permission: "insights:write",
    resource_key: {:dashboard, :name},
    scope: :project,
    input: Input,
    output: Dashboard,
    http: {:post, "/api/v1/projects/:project_id/dashboards/grafana"},
    risk: :write,
    toolset: :insights,
    pii_output: true,
    undo: {:inverse, "dashboards.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          url: "https://grafana.com/grafana/dashboards/1860-node-exporter-full/",
          skip: ["g17"]
        },
        output:
          Dashboard.example(%{
            name: "Node Exporter Full",
            description: nil,
            tiles: [ImportGrafanaPreview.example_tile().tile],
            variables: %{"range" => "24h", "params" => %{"node" => "web-1"}}
          }),
        note: "a dashboard of grafana.com without one panel"
      }
    ]

  @impl true
  # the URL is fetched and the variables' values are queried outside the transaction
  def prepare(actor, input, opts) do
    with {:ok, plan} <- plan(actor, input, opts), do: {:ok, Keyword.put(opts, :plan, plan)}
  end

  defp plan(actor, input, opts) do
    with {:ok, target} <- GrafanaShape.env(opts[:target], input.env_id),
         {:ok, json} <- GrafanaShape.json(input),
         do: GrafanaShape.plan(actor, input, json, target, opts)
  end

  @impl true
  def run(actor, input, opts) do
    project = opts[:target]

    with {:ok, plan} <- if(opts[:plan], do: {:ok, opts[:plan]}, else: plan(actor, input, opts)),
         {:ok, attrs} <- Import.attrs(plan, input.skip || [], input.name),
         {:ok, icon} <- Icon.attrs(input, opts),
         {:ok, attrs} <-
           attrs
           |> Map.merge(icon)
           |> Map.put(:private, input.private)
           |> Dashboard.ownership(nil, actor, project),
         {:ok, d} <- Dashboards.create(project.project_id, attrs, actor.id) do
      {:ok, Dashboard.render(d, actor, project),
       %{name: [nil, d.name], tiles: [nil, length(d.tiles)]}}
    end
  end
end
