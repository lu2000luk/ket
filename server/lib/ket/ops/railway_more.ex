defmodule Ket.Ops.Railway.MoreSchemas do
  @moduledoc false
  # shared views, inputs and examples of the #574 Ops (autoscale, cluster diagnose, Sign in with Railway; 27 §16)
  alias Ket.Ops.Railway.ExtrasSchemas
  alias Ket.Railway.Autoscale
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}
  @nint %Schema{type: :integer, nullable: true}
  @nnum %Schema{type: :number, nullable: true}

  def org_id,
    do: %Schema{type: :string, description: "Org id (`org_...`) the call is audited under"}

  def name, do: %Schema{type: :string, maxLength: 63, description: "the rule's name"}

  def org, do: "org_01h455vb4pex5vsknk084sn02q"

  # the connection, or the conflict every Op here answers without one
  def connection, do: ExtrasSchemas.connection()

  def metric,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "metric rules: the series read every minute",
      properties: %{
        metric: %Schema{
          type: :string,
          maxLength: 200,
          description: "a KRM or Railway metric name"
        },
        agg: %Schema{
          type: :string,
          description: "per-minute aggregation of krm_metrics.query (default avg)"
        },
        combine: %Schema{
          type: :string,
          enum: ["avg", "max", "min", "sum"],
          description: "across the matching series (default avg)"
        },
        monitor_id: %Schema{
          type: :string,
          nullable: true,
          description: "a krm_ monitor (default the service's Railway monitor)"
        },
        labels: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "series label filters"
        }
      }
    }

  def schedule,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "schedule rules: the replicas per region by time of day",
      properties: %{
        timezone: %Schema{type: :string, description: "IANA time zone (default Etc/UTC)"},
        default: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 64,
          description: "replicas outside the windows"
        },
        windows: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{
            type: :object,
            properties: %{
              days: %Schema{
                type: :array,
                items: %Schema{type: :integer, minimum: 1, maximum: 7},
                description: "1 = Monday (default every day)"
              },
              from: %Schema{type: :string, description: "HH:MM"},
              to: %Schema{type: :string, description: "HH:MM; before from wraps past midnight"},
              replicas: %Schema{type: :integer, minimum: 1, maximum: 64}
            }
          }
        }
      }
    }

  @doc false
  # the writable fields of a rule (create and update)
  def rule_input,
    do: %{
      service_id: %Schema{
        type: :string,
        nullable: true,
        maxLength: 64,
        description: "a tracked service with allow_writes (null: Ket's own service)"
      },
      enabled: %Schema{type: :boolean, description: "acts only when true (default false)"},
      kind: %Schema{type: :string, enum: ["metric", "schedule"]},
      metric: metric(),
      scale_out_above: %Schema{type: :number, nullable: true},
      scale_in_below: %Schema{type: :number, nullable: true},
      for_s: %Schema{
        type: :integer,
        minimum: 60,
        maximum: 3600,
        description: "seconds every point must cross the threshold (default 300)"
      },
      schedule: schedule(),
      min: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 64,
        description: "replicas per region (default 1)"
      },
      max: %Schema{
        type: :integer,
        nullable: true,
        minimum: 1,
        maximum: 64,
        description: "replicas per region"
      },
      step: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 16,
        description: "replicas per action (default 1)"
      },
      cooldown_s: %Schema{
        type: :integer,
        minimum: 300,
        maximum: 86_400,
        description: "seconds between two actions (default 600)"
      },
      regions: %Schema{
        type: :array,
        maxItems: 16,
        items: %Schema{type: :string, maxLength: 63},
        description: "Railway regions it scales (empty: the service's regions now)"
      }
    }

  def rule,
    do: %Schema{
      type: :object,
      properties:
        Map.merge(rule_input(), %{
          name: %Schema{type: :string},
          service_id: @nstr,
          max: @nint,
          last_action_at: @nstr,
          last_change_id: %Schema{
            type: :string,
            nullable: true,
            description: "its last `rsc_` change"
          },
          last_evaluation: %Schema{
            type: :object,
            nullable: true,
            additionalProperties: true,
            description:
              "decision (scale_out, scale_in, schedule, hold, no_data, cooldown, in_flight, refused, error), value, at"
          },
          created_by: @nstr,
          inserted_at: @nstr,
          updated_at: @nstr
        })
    }

  def rule_example(over \\ %{}) do
    Map.merge(
      %{
        name: "cpu",
        service_id: nil,
        enabled: true,
        kind: "metric",
        metric: %{
          "metric" => "railway.cpu",
          "agg" => "avg",
          "combine" => "avg",
          "monitor_id" => nil,
          "labels" => %{}
        },
        scale_out_above: 0.8,
        scale_in_below: 0.3,
        for_s: 300,
        schedule: nil,
        min: 1,
        max: 4,
        step: 1,
        cooldown_s: 600,
        regions: [],
        last_action_at: "2026-12-09T10:05:00.000000Z",
        last_change_id: "rsc_01jf3k8m2xq7v9w4b6n5t0r1ya",
        last_evaluation: %{
          "decision" => "hold",
          "value" => 0.52,
          "at" => "2026-12-09T10:20:00.000Z"
        },
        created_by: "mem_01h455vb4pex5vsknk084sn02s",
        inserted_at: "2026-12-09T09:00:00.000000Z",
        updated_at: "2026-12-09T09:00:00.000000Z"
      },
      over
    )
  end

  def nnum, do: @nnum

  @doc false
  # the rule fields of an Op input, without org_id/name; `nulls` the ones sent as an explicit null
  def attrs(input, opts) do
    input
    |> Ket.Op.params()
    |> Map.drop([:org_id, :name])
    |> Map.merge(Ket.Op.nulls(opts, [:service_id, :max, :scale_out_above, :scale_in_below]))
  end

  def view(r), do: Autoscale.view(r)
end

defmodule Ket.Ops.Railway.AutoscaleList do
  @moduledoc "Op `railway_autoscale.list` (27 §16 idea 7)."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleListInput",
      type: :object,
      properties: Map.put(Page.input(), :org_id, M.org_id()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleListOutput",
      type: :object,
      properties: %{items: %Schema{type: :array, items: M.rule()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "railway_autoscale.list",
    summary: "List the Railway autoscale rules",
    description: """
    The autoscale rules of the instance's Railway connection, by name, paged with limit/after: Ket-driven
    horizontal scaling of Ket's own service or of a tracked service with allow_writes. A metric rule scales out
    (or in) by step replicas per region when every minute of the last for_s seconds of a KRM or Railway metric is
    above scale_out_above (or below scale_in_below); a schedule rule sets the replicas of the time window in force.
    Each has its bounds (min, max), cooldown_s, regions, its last evaluation and its last rsc_ change. Empty when
    Ket is not connected to Railway. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/autoscale"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: M.org(), limit: 20},
        output: %{items: [M.rule_example()], next: nil},
        note: "one CPU rule"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    rules = if i = Ket.Railway.connection(), do: Autoscale.list(i), else: []

    with {:ok, {rows, next}} <- Ket.Repo.Page.list(rules, & &1.name, input.limit, input.after),
         do: {:ok, %{items: Enum.map(rows, &M.view/1), next: next}}
  end
end

defmodule Ket.Ops.Railway.AutoscaleGet do
  @moduledoc "Op `railway_autoscale.get` (27 §16 idea 7)."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleGetInput",
      type: :object,
      properties: %{org_id: M.org_id(), name: M.name()},
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    OpenApiSpex.schema(Map.put(M.rule(), :title, "RailwayAutoscaleGetOutput"))
  end

  use Ket.Op,
    name: "railway_autoscale.get",
    summary: "Get a Railway autoscale rule",
    description: """
    One autoscale rule of the instance's Railway connection by name (see railway_autoscale.list): its kind, metric
    and thresholds or schedule, bounds, cooldown, regions, whether it is enabled, its last evaluation (decision,
    value, the reason it held) and its last rsc_ change. not_found for an unknown name; conflict when Ket is not
    connected to Railway. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/autoscale/:name"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{input: %{org_id: M.org(), name: "cpu"}, output: M.rule_example(), note: "the CPU rule"}
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, i} <- M.connection(),
         {:ok, r} <- Autoscale.fetch(i, input.name),
         do: {:ok, M.view(r)}
  end
end

defmodule Ket.Ops.Railway.AutoscaleCreate do
  @moduledoc "Op `railway_autoscale.create` (27 §16 idea 7)."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleCreateInput",
      type: :object,
      properties: Map.merge(M.rule_input(), %{org_id: M.org_id(), name: M.name()}),
      required: [:org_id, :name, :kind],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    OpenApiSpex.schema(Map.put(M.rule(), :title, "RailwayAutoscaleCreateOutput"))
  end

  use Ket.Op,
    name: "railway_autoscale.create",
    summary: "Create a Railway autoscale rule",
    description: """
    Adds an autoscale rule (at most 20) to the instance's Railway connection, off until enabled. kind metric:
    metric {metric, agg, combine, monitor_id, labels} and scale_out_above and/or scale_in_below, held for for_s
    (60..3600, default 300). kind schedule: schedule {timezone, default, windows [{days, from, to, replicas}]}.
    Bounds per region: min (default 1) and max (at most 64); step (default 1) replicas per action; cooldown_s
    (300..86400, default 600) between actions; regions (empty: the service's regions). Actions go through the scale
    path (railway_scale.apply's preflight, an rsc_ change, audit actor railway_autoscale:<name>). service_id
    targets a tracked service whose allow_writes is on (conflict writes_off otherwise). invalid_input for a bad
    rule, conflict for a taken name. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/autoscale"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: M.org(),
          name: "office-hours",
          kind: "schedule",
          enabled: true,
          schedule: %{
            timezone: "Europe/Rome",
            default: 2,
            windows: [%{days: [1, 2, 3, 4, 5], from: "08:00", to: "20:00", replicas: 4}]
          },
          max: 4
        },
        output:
          M.rule_example(%{
            name: "office-hours",
            kind: "schedule",
            metric: nil,
            scale_out_above: nil,
            scale_in_below: nil,
            schedule: %{
              "timezone" => "Europe/Rome",
              "default" => 2,
              "windows" => [
                %{"days" => [1, 2, 3, 4, 5], "from" => "08:00", "to" => "20:00", "replicas" => 4}
              ]
            },
            last_action_at: nil,
            last_change_id: nil,
            last_evaluation: nil
          }),
        note: "4 replicas on weekdays 08:00-20:00 in Rome, else 2"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, i} <- M.connection(),
         {:ok, r} <-
           Autoscale.create(i, Map.put(M.attrs(input, opts), :name, input.name), actor.id),
         do: {:ok, M.view(r)}
  end
end

defmodule Ket.Ops.Railway.AutoscaleUpdate do
  @moduledoc "Op `railway_autoscale.update` (27 §16 idea 7)."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleUpdateInput",
      type: :object,
      properties: Map.merge(M.rule_input(), %{org_id: M.org_id(), name: M.name()}),
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    OpenApiSpex.schema(Map.put(M.rule(), :title, "RailwayAutoscaleUpdateOutput"))
  end

  use Ket.Op,
    name: "railway_autoscale.update",
    summary: "Change a Railway autoscale rule",
    description: """
    Changes an autoscale rule of the instance's Railway connection (fields as railway_autoscale.create; absent ones
    keep their value, null clears service_id, max and the thresholds): enable or disable it, move its thresholds,
    bounds, cooldown, schedule or regions. The whole rule is checked again. not_found for an unknown name. Needs
    instance admin; audited with each field's old and new value.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/admin/railway/autoscale/:name"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: M.org(), name: "cpu", max: 6, cooldown_s: 900},
        output: M.rule_example(%{max: 6, cooldown_s: 900}),
        note: "allow six replicas, act at most every 15 minutes"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- M.connection(),
         {:ok, {old, new}} <- Autoscale.update(i, input.name, M.attrs(input, opts)) do
      {ov, nv} = {M.view(old), M.view(new)}

      changes =
        for {k, v} <- nv,
            k not in [:updated_at, :inserted_at],
            Map.get(ov, k) != v,
            into: %{},
            do: {k, [ov[k], v]}

      {:ok, nv, changes}
    end
  end
end

defmodule Ket.Ops.Railway.AutoscaleDelete do
  @moduledoc "Op `railway_autoscale.delete` (27 §16 idea 7)."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleDeleteInput",
      type: :object,
      properties: %{org_id: M.org_id(), name: M.name()},
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleDeleteOutput",
      type: :object,
      properties: %{name: %Schema{type: :string}, deleted: %Schema{type: :boolean}}
    })
  end

  use Ket.Op,
    name: "railway_autoscale.delete",
    summary: "Delete a Railway autoscale rule",
    description: """
    Deletes an autoscale rule of the instance's Railway connection; its rsc_ scale changes stay in
    railway_scale.changes and the replicas stay as they are. not_found for an unknown name. Needs instance admin;
    audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/orgs/:org_id/admin/railway/autoscale/:name"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: M.org(), name: "cpu"},
        output: %{name: "cpu", deleted: true},
        note: "drop the rule"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, i} <- M.connection(),
         {:ok, r} <- Autoscale.delete(i, input.name),
         do:
           {:ok, %{name: r.name, deleted: true},
            %{name: [r.name, nil], kind: [to_string(r.kind), nil]}}
  end
end

defmodule Ket.Ops.Railway.AutoscaleEvaluate do
  @moduledoc "Op `railway_autoscale.evaluate` (27 §16 idea 7): a dry run over the last hour."
  alias Ket.Ops.Railway.MoreSchemas, as: M
  alias Ket.Railway.Autoscale

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleEvaluateInput",
      type: :object,
      properties: %{
        org_id: M.org_id(),
        name: M.name(),
        layout: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :integer, minimum: 0, maximum: 64},
          description: "region → replicas to start from (default what Railway reports now)"
        }
      },
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    layout = %Schema{type: :object, additionalProperties: %Schema{type: :integer}}

    OpenApiSpex.schema(%{
      title: "RailwayAutoscaleEvaluateOutput",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        layout: layout,
        steps: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              at: %Schema{type: :string},
              value: M.nnum(),
              decision: %Schema{
                type: :string,
                description: "scale_out, scale_in, schedule, no_data or cooldown"
              },
              layout: layout,
              acted: %Schema{type: :boolean}
            }
          }
        },
        actions: %Schema{type: :integer},
        final: layout,
        last_action_at: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "railway_autoscale.evaluate",
    summary: "Dry-run a Railway autoscale rule over the last hour",
    description: """
    Replays an autoscale rule (enabled or not) minute by minute over the last hour from the service's layout now
    (or layout), with its thresholds, schedule, bounds and cooldown, and sends nothing to Railway. Answers the
    minutes whose decision is not a plain hold (scale_out, scale_in, schedule, no_data, cooldown) with the value read and the layout
    after, the number of actions and the final layout: check a rule before enabling it. Railway's preflight
    (railway_scale.preview) is not replayed. not_found for an unknown name. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/autoscale/:name/evaluate"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: M.org(), name: "cpu"},
        output: %{
          name: "cpu",
          layout: %{"europe-west4-drams3a" => 2},
          steps: [
            %{
              at: "2026-12-09T10:12:00.000Z",
              value: 0.91,
              decision: "scale_out",
              layout: %{"europe-west4-drams3a" => 3},
              acted: true
            }
          ],
          actions: 1,
          final: %{"europe-west4-drams3a" => 3},
          last_action_at: "2026-12-09T10:12:00.000Z"
        },
        note: "one scale-out in the last hour"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, i} <- M.connection(),
         {:ok, r} <- Autoscale.fetch(i, input.name),
         do: Autoscale.dry_run(i, r, layout: Map.get(input, :layout))
  end
end

defmodule Ket.Ops.Railway.ClusterDiagnose do
  @moduledoc "Op `railway_cluster.diagnose` (27 §16 idea 13)."
  alias Ket.Railway.Diagnose

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayClusterDiagnoseInput",
      type: :object,
      properties: %{
        org_id: M.org_id(),
        replica_id: %Schema{
          type: :string,
          maxLength: 64,
          description:
            "read the DNS and network flow logs of this replica (default the unclustered ones)"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    nstr = %Schema{type: :string, nullable: true}

    rows = %Schema{
      type: :array,
      nullable: true,
      items: %Schema{type: :object, additionalProperties: true}
    }

    OpenApiSpex.schema(%{
      title: "RailwayClusterDiagnoseOutput",
      type: :object,
      properties: %{
        checks: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              check: %Schema{type: :string},
              status: %Schema{type: :string, enum: ["ok", "warn", "error", "info"]},
              detail: %Schema{type: :string}
            }
          }
        },
        strategy: %Schema{type: :string},
        strategy_note: nstr,
        polled_at: %Schema{
          type: :integer,
          nullable: true,
          description: "the strategy's last poll (ms)"
        },
        peers: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              node: %Schema{type: :string},
              address: nstr,
              via: %Schema{type: :array, items: %Schema{type: :string}},
              error: nstr
            }
          }
        },
        connected: %Schema{type: :boolean, description: "Ket is connected to Railway"},
        api_error: nstr,
        replicas: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              region: nstr,
              status: nstr,
              node: nstr,
              clustered: %Schema{type: :boolean, nullable: true},
              dns_logs: rows,
              flow_logs: rows,
              logs_error: nstr
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "railway_cluster.diagnose",
    summary: "Diagnose Ket's cluster on Railway",
    description: """
    Why Ket's replicas on Railway do not cluster: the checks of ket doctor on this node (Railway detected, cluster
    strategy, private DNS answering for the service, the distribution and EPMD ports of each replica, the cluster
    cookie, single-node backends with several replicas), the strategy's last poll (peers, how they were found,
    connection errors), and Ket's replicas with their Railway status and cluster state. For each running but
    unclustered replica (or replica_id) it reads Railway's dnsQueryLogs and networkFlowLogs (the newest 50: the
    names resolved and their answers, the flows refused or dropped); logs_error says why they are missing.
    connected is false without the Railway connection (the local checks still run). Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/cluster/diagnose"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          checks: [
            %{
              check: "private DNS",
              status: "ok",
              detail: "ket.railway.internal answers 2 addresses"
            },
            %{check: "replica ports", status: "error", detail: "[fd12:3456:789a::4]:9100 refused"}
          ],
          strategy: "railway",
          strategy_note: nil,
          polled_at: 1_765_274_700_000,
          peers: [
            %{
              node: "ket@fd12:3456:789a::4",
              address: "fd12:3456:789a::4",
              via: ["dns"],
              error: "econnrefused"
            }
          ],
          connected: true,
          api_error: nil,
          replicas: [
            %{
              id: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
              region: "europe-west4-drams3a",
              status: "RUNNING",
              node: nil,
              clustered: false,
              dns_logs: [
                %{"name" => "ket.railway.internal.", "type" => "AAAA", "rcode" => "NOERROR"}
              ],
              flow_logs: [
                %{"dst" => "fd12:3456:789a::4:9100", "drop_cause" => "connection refused"}
              ],
              logs_error: nil
            }
          ]
        },
        note: "the distribution port is closed on one replica"
      }
    ]

  @impl true
  def run(_actor, input, _opts), do: {:ok, Diagnose.run(replica_id: Map.get(input, :replica_id))}
end

defmodule Ket.Ops.Railway.OAuthSchemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  def client,
    do: %{
      configured: %Schema{type: :boolean, description: "an OAuth app is registered"},
      client_id: %Schema{type: :string, nullable: true},
      scopes: %Schema{type: :array, items: %Schema{type: :string}},
      redirect_uri: %Schema{
        type: :string,
        description: "register this callback with the Railway OAuth app"
      },
      updated_at: %Schema{type: :string, nullable: true}
    }

  def client_example(over \\ %{}),
    do:
      Map.merge(
        %{
          configured: true,
          client_id: "rw_oauth_3f0c9e2a",
          scopes: ["openid", "email", "offline_access", "workspace:viewer", "project:member"],
          redirect_uri: "https://ket.example.com/oauth/railway/callback",
          updated_at: "2026-12-09T09:00:00Z"
        },
        over
      )
end

defmodule Ket.Ops.Railway.OAuthGet do
  @moduledoc "Op `railway_oauth.get` (27 §16 idea 12)."
  alias Ket.Ops.Railway.OAuthSchemas
  alias Ket.Railway.OAuth

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M

    OpenApiSpex.schema(%{
      title: "RailwayOAuthGetInput",
      type: :object,
      properties: %{org_id: M.org_id()},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.OAuthSchemas

    OpenApiSpex.schema(%{
      title: "RailwayOAuthGetOutput",
      type: :object,
      properties: OAuthSchemas.client()
    })
  end

  use Ket.Op,
    name: "railway_oauth.get",
    summary: "Show the Sign in with Railway app",
    description: """
    The Railway OAuth app registered for Sign in with Railway: whether one is configured, its client_id, the scopes
    asked and the redirect_uri to register with Railway (KET_PUBLIC_URL + /oauth/railway/callback). The client
    secret is never returned. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/oauth"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: OAuthSchemas.client_example(),
        note: "set up"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, OAuth.client()}
end

defmodule Ket.Ops.Railway.OAuthUpdate do
  @moduledoc "Op `railway_oauth.update` (27 §16 idea 12)."
  alias Ket.Ops.Railway.OAuthSchemas
  alias Ket.Railway.OAuth

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayOAuthUpdateInput",
      type: :object,
      properties: %{
        org_id: M.org_id(),
        client_id: %Schema{
          type: :string,
          nullable: true,
          maxLength: 256,
          description: "the Railway OAuth app's client id (null removes the app)"
        },
        client_secret: %Schema{
          type: :string,
          maxLength: 2048,
          description: "required with a new client_id; absent keeps the stored one"
        },
        scopes: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{type: :string, maxLength: 64},
          description: "Railway scopes, openid included"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.OAuthSchemas

    OpenApiSpex.schema(%{
      title: "RailwayOAuthUpdateOutput",
      type: :object,
      properties: OAuthSchemas.client()
    })
  end

  use Ket.Op,
    name: "railway_oauth.update",
    summary: "Register the Sign in with Railway app",
    description: """
    Registers the Railway OAuth app that lets admins connect Ket with Sign in with Railway instead of pasting a
    token: client_id, client_secret (sealed with the vault key, never returned) and scopes (default openid email
    offline_access workspace:viewer project:member; offline_access gives the refresh token Ket renews access tokens
    with). client_id null removes the app (existing connections keep working until their token expires). Register
    redirect_uri from railway_oauth.get with Railway. Needs instance admin; audited without the secret.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/orgs/:org_id/admin/railway/oauth"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    sensitive_inputs: [:client_secret],
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          client_id: "rw_oauth_3f0c9e2a",
          client_secret: "rw_secret_6b1d4e7fa8c90d1e"
        },
        output: OAuthSchemas.client_example(),
        note: "the app registered in Railway's settings"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:org_id])
      |> Map.merge(Ket.Op.nulls(opts, [:client_id]))

    with {:ok, {old, new}} <- OAuth.configure(attrs) do
      changes = %{
        client_id: [old.client_id, new.client_id],
        scopes: [old.scopes, new.scopes],
        client_secret: [nil, if(Map.has_key?(attrs, :client_secret), do: "(changed)")]
      }

      {:ok, new, changes}
    end
  end
end

defmodule Ket.Ops.Railway.OAuthStart do
  @moduledoc "Op `railway_oauth.start` (27 §16 idea 12)."
  alias Ket.Railway.OAuth

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayOAuthStartInput",
      type: :object,
      properties: %{
        org_id: M.org_id(),
        env_id: %Schema{
          type: :string,
          description: "the Ket env (`env_...`) that receives Ket's own Railway metrics"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayOAuthStartOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "send the browser here"},
        state: %Schema{type: :string},
        expires_at: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "railway_oauth.start",
    summary: "Start Sign in with Railway",
    description: """
    Starts Sign in with Railway for the calling admin: answers Railway's authorization URL (PKCE S256, a state good
    for 10 minutes, prompt=consent for the refresh token). Send the browser there; Railway returns it to
    /oauth/railway/callback, which finishes with railway_oauth.complete and stores the connection like
    railway.connect (env_id receives Ket's own metrics). conflict not_configured until railway_oauth.update
    registered the app. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/oauth/start"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02r"
        },
        output: %{
          url:
            "https://backboard.railway.com/oauth/auth?response_type=code&client_id=rw_oauth_3f0c9e2a",
          state: "q7v9w4b6n5t0r1yaq7v9w4b6n5t0r1ya",
          expires_at: "2026-12-09T10:10:00.000Z"
        },
        note: "the connect banner's Sign in with Railway button"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, r} <- OAuth.start(actor.id, opts[:target].org_id, env_id: Map.get(input, :env_id)),
         do: {:ok, r, %{env_id: [nil, Map.get(input, :env_id)]}}
  end
end

defmodule Ket.Ops.Railway.OAuthComplete do
  @moduledoc "Op `railway_oauth.complete` (27 §16 idea 12): what `/oauth/railway/callback` runs."
  alias Ket.Ops.Railway.Schemas
  alias Ket.Railway.OAuth

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.MoreSchemas, as: M
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RailwayOAuthCompleteInput",
      type: :object,
      properties: %{
        org_id: M.org_id(),
        state: %Schema{type: :string, maxLength: 128},
        code: %Schema{type: :string, maxLength: 2048}
      },
      required: [:org_id, :state, :code],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Railway.Schemas

    OpenApiSpex.schema(%{
      title: "RailwayOAuthCompleteOutput",
      type: :object,
      properties: %{connection: Schemas.connection(), check: Schemas.check()}
    })
  end

  use Ket.Op,
    name: "railway_oauth.complete",
    summary: "Finish Sign in with Railway",
    description: """
    Finishes a Sign in with Railway started by the same admin (railway_oauth.start): takes the state once, exchanges
    Railway's code for tokens, checks the access token like railway.token_check and stores it as the instance's
    Railway connection (as railway.connect: a rotation when one exists), with its refresh token in the vault; Ket
    renews the access token before it expires. not_found for an unknown, used or expired state; forbidden when
    another admin started it. Needs instance admin; audited without the code or tokens.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/admin/railway/oauth/complete"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    sensitive_inputs: [:code, :state],
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          state: "q7v9w4b6n5t0r1yaq7v9w4b6n5t0r1ya",
          code: "c0de-6b1d-4e7f"
        },
        output: %{
          connection: Schemas.connection_example(),
          check: Schemas.check_example()
        },
        note: "the callback after Railway's consent screen"
      }
    ]

  # the token exchange and the connection run before (outside) the Op's transaction
  @impl true
  def prepare(actor, input, opts) do
    with {:ok, r} <- complete(actor, input), do: {:ok, Keyword.put(opts, :railway_oauth, r)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, {i, changes, check}} <- completed(actor, input, opts),
         do: {:ok, %{connection: Ket.Railway.connection_view(i), check: check}, changes}
  end

  defp completed(actor, input, opts) do
    case opts[:railway_oauth] do
      nil -> complete(actor, input)
      r -> {:ok, r}
    end
  end

  defp complete(actor, input) do
    with {:ok, i, changes, check} <- OAuth.complete(input.state, input.code, actor.id),
         do: {:ok, {i, Map.drop(changes, [:token]), check}}
  end
end
