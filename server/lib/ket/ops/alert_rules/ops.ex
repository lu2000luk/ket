defmodule Ket.Ops.AlertRules.Metrics do
  @moduledoc "Op `alert_rules.metrics` (12 §4.2)."
  alias Ket.Ops.AlertRules.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesMetricsInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          kind: %Schema{type: :string, enum: ["threshold", "event"]},
          krm: %Schema{
            type: :boolean,
            description:
              "also list the KRM metric names the scope's monitors sent (krm.metric pickers)"
          },
          krm_metric: %Schema{
            type: :string,
            maxLength: 200,
            description: "also list this KRM metric's label keys and values (implies krm)"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesMetricsOutput",
      type: :object,
      properties: %{
        metrics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              title: %Schema{type: :string},
              description: %Schema{type: :string},
              kind: %Schema{type: :string, enum: ["threshold", "event"]},
              source: %Schema{
                type: :string,
                description: "analytics, node, oban, appdb, integrations or events"
              },
              scope: %Schema{
                type: :string,
                enum: ["env", "instance", "any"],
                description: "env: per environment; instance: org rules only; any: every level"
              },
              unit: %Schema{type: :string},
              aggregations: %Schema{type: :array, items: %Schema{type: :string}},
              default: %Schema{type: :string, nullable: true},
              filters: %Schema{type: :array, items: %Schema{type: :string}},
              group_by: %Schema{type: :array, items: %Schema{type: :string}},
              recovery: %Schema{
                type: :string,
                nullable: true,
                description: "event metrics: the event type that resolves the incident"
              },
              any_label: %Schema{
                type: :boolean,
                description: "KRM metrics: filters and group_by also take any label"
              }
            }
          }
        },
        krm: %Schema{
          type: :object,
          description:
            "with krm or krm_metric: the scope's KRM metric names and the metric's labels",
          properties: %{
            metrics: %Schema{type: :array, items: %Schema{type: :string}},
            labels: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                properties: %{
                  key: %Schema{type: :string},
                  values: %Schema{type: :array, items: %Schema{type: :string}}
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "alert_rules.metrics",
    summary: "List alert metrics",
    description: """
    The metric catalog of ops alert rules: threshold metrics (analytics: script duration, errors, error rate,
    timeouts, AI error rate, latency, spend, ingest warnings, event.custom over the env's own events, per
    environment; node: WAL fill, flush lag, free
    disk, readiness, analytics insert errors, script runtime restarts, memory; app: job backlog, oldest job age,
    app DB size, failing integrations) with their unit, aggregations, filters and group-by keys, and event metrics
    (export.failed, connector.failing, script.quarantined ...) with the event that resolves them. Instance metrics
    only fit org rules. KRM (resource monitors): krm.metric over any node metric (filter metric; any series label
    filters and groups), krm.offline, krm.check, krm.buffer, krm.config. krm: true adds the metric names the
    scope's monitors sent, krm_metric its label keys and values (project_id/env_id narrow the scope).
    """,
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/alert-rules/metrics"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, kind: "threshold"},
        output: %{
          metrics: [
            %{
              key: "script.error_rate",
              title: "Script error rate",
              description: "Share of failed invocations",
              kind: "threshold",
              source: "analytics",
              scope: "env",
              unit: "%",
              aggregations: ["ratio"],
              default: "ratio",
              filters: ["script", "hook", "hook_class", "runtime"],
              group_by: ["script", "hook", "hook_class", "runtime"]
            }
          ]
        },
        note: "threshold metrics"
      },
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          kind: "threshold",
          krm_metric: "system.filesystem.utilization"
        },
        output: %{
          metrics: [
            %{
              key: "krm.metric",
              title: "Node metric",
              description:
                "Any metric a resource monitor sends (filter metric, required; any series label filters and groups)",
              kind: "threshold",
              source: "krm",
              scope: "env",
              unit: "",
              aggregations: ["avg", "min", "max", "p95", "last", "sum", "increase", "rate"],
              default: "avg",
              filters: ["metric", "monitor", "profile"],
              group_by: ["monitor"],
              any_label: true
            }
          ],
          krm: %{
            metrics: ["system.cpu.utilization", "system.filesystem.utilization"],
            labels: [
              %{key: "monitor", values: ["db-1", "web-1"]},
              %{key: "mountpoint", values: ["/", "/data"]}
            ]
          }
        },
        note: "KRM pickers of a node metric rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    metrics = Enum.filter(Ket.AlertRules.metrics(), &(input.kind in [nil, &1.kind]))

    if input.krm || input.krm_metric do
      with {:ok, krm} <- Ket.AlertRules.krm_catalog(opts[:target], input.krm_metric),
           do: {:ok, %{metrics: metrics, krm: krm}}
    else
      {:ok, %{metrics: metrics}}
    end
  end
end

defmodule Ket.Ops.AlertRules.List do
  @moduledoc "Op `alert_rules.list` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesListInput",
      type: :object,
      properties: Map.merge(Schemas.scope_properties(), Page.search_input("name or metric")),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesListOutput",
      type: :object,
      properties: %{rules: %Schema{type: :array, items: RuleView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "alert_rules.list",
    summary: "List alert rules",
    description: """
    Lists ops alert rules oldest first, paged with limit/after; q searches name and metric. Org scope (org_id only):
    the instance rules (seeded defaults included); project scope: the project's rules and its environments'; with
    env_id: that environment's and the project's. Each has its metric, filters, aggregation, condition (op,
    threshold, window_s, for_s, resolve_after, no_data), group_by, severity, routes, repeat interval and mute.
    """,
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/alert-rules"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, env_id: Schemas.ids().env_id},
        output: %{rules: [Schemas.rule_example()], next: nil},
        note: "an environment's rules"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- AlertRules.list_rules(opts[:target], Page.opts(input)) do
      {:ok, %{rules: Enum.map(rows, &Schemas.rule/1), next: next}}
    end
  end
end

defmodule Ket.Ops.AlertRules.Get do
  @moduledoc "Op `alert_rules.get` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesGetInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :id, %Schema{type: :string, description: "`alr_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_rules.get",
    summary: "Get an alert rule",
    description: "Reads one ops alert rule visible from the scope (see alert_rules.list).",
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: RuleView,
    http: {:get, "/api/v1/orgs/:org_id/alert-rules/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, env_id: Schemas.ids().env_id, id: Schemas.ids().id},
        output: Schemas.rule_example(),
        note: "one rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- AlertRules.get_rule(opts[:target], input.id), do: {:ok, Schemas.rule(r)}
  end
end

defmodule Ket.Ops.AlertRules.Create do
  @moduledoc "Op `alert_rules.create` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesCreateInput",
      type: :object,
      properties: Map.merge(Schemas.scope_properties(), Schemas.rule_properties()),
      required: [:org_id, :name, :metric],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_rules.create",
    summary: "Create an alert rule",
    description: """
    Adds an ops alert rule at the scope's level: org (org_id only: an instance rule, needs instance:admin; any
    metric), project (all its environments; env metrics get an env label) or environment. A threshold rule
    compares the metric's aggregation over window_s with op/threshold every minute: pending, firing after for_s,
    resolved after resolve_after clean evaluations; group_by opens one incident per group. An event rule fires on
    each event of its type. Metric event.custom watches events apps, servers or scripts send: filters event (name,
    * globs, required) and prop.<key> (property values); aggregation count, sum/avg/min/max/p95 of filters.property
    (numeric), unique_users, or absence (op < threshold 1 by default: fires when no matching event arrived within
    window_s). Routes name notification_channel integrations (min_severity, notify_resolved, quiet hours); without
    routes the scope's default routes apply. Preview with alert_rules.test.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: RuleView,
    http: {:post, "/api/v1/orgs/:org_id/alert-rules"},
    risk: :write,
    toolset: :integrations,
    undo: {:inverse, "alert_rules.delete"},
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          name: "Checkout script errors",
          metric: "script.error_rate",
          filters: %{"script" => "checkout-*"},
          op: ">",
          threshold: 5,
          for_s: 120,
          group_by: ["script"],
          severity: "error",
          routes: [%{integration: "ops-ntfy", notify_resolved: true}]
        },
        output: Schemas.rule_example(),
        note: "error rate of the checkout scripts, per script"
      },
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          name: "No signups",
          metric: "event.custom",
          aggregation: "absence",
          filters: %{"event" => "signup", "prop.plan" => "pro"},
          window_s: 3600,
          severity: "warning"
        },
        output:
          Schemas.rule_example(%{
            name: "No signups",
            metric: "event.custom",
            aggregation: "absence",
            filters: %{"event" => "signup", "prop.plan" => "pro"},
            op: "<",
            threshold: 1.0,
            window_s: 3600,
            for_s: 0,
            group_by: [],
            severity: "warning",
            routes: []
          }),
        note: "fire when no pro signup event arrived for an hour"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, r} <-
           AlertRules.create_rule(target, Schemas.rule_attrs(input), Schemas.created_by(actor)) do
      {:ok, Schemas.rule(r), %{name: [nil, r.name], metric: [nil, r.metric]}}
    end
  end
end

defmodule Ket.Ops.AlertRules.Update do
  @moduledoc "Op `alert_rules.update` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesUpdateInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Schemas.rule_properties())
        |> Map.put(:id, %Schema{type: :string, description: "`alr_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_rules.update",
    summary: "Update an alert rule",
    description: """
    Changes the given fields of an ops alert rule (routes, filters and group_by are replaced whole). enabled: false
    resolves its open incidents without notifying. Instance rules (org scope) need instance:admin.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: RuleView,
    http: {:patch, "/api/v1/orgs/:org_id/alert-rules/:id"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().id,
          threshold: 10
        },
        output: Schemas.rule_example(%{threshold: 10}),
        note: "raise the threshold"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, r, changes} <- AlertRules.update_rule(target, input.id, Schemas.rule_attrs(input)) do
      {:ok, Schemas.rule(r), Map.new(changes, fn {k, v} -> {k, [nil, v]} end)}
    end
  end
end

defmodule Ket.Ops.AlertRules.Delete do
  @moduledoc "Op `alert_rules.delete` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesDeleteInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :id, %Schema{type: :string, description: "`alr_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_rules.delete",
    summary: "Delete an alert rule",
    description:
      "Deletes an ops alert rule; its open incidents resolve without notifying, past incidents stay. Cannot be undone.",
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: RuleView,
    http: {:delete, "/api/v1/orgs/:org_id/alert-rules/:id"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, env_id: Schemas.ids().env_id, id: Schemas.ids().id},
        output: Schemas.rule_example(),
        note: "remove a rule"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, r} <- AlertRules.delete_rule(target, input.id) do
      {:ok, Schemas.rule(r), %{deleted: [nil, r.id]}}
    end
  end
end

defmodule Ket.Ops.AlertRules.Mute do
  @moduledoc "Op `alert_rules.mute` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{RuleView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesMuteInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: %Schema{type: :string, description: "`alr_...`"},
          minutes: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 43_200,
            description: "mute this long from now; 0 unmutes"
          }
        }),
      required: [:org_id, :id, :minutes],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_rules.mute",
    summary: "Mute an alert rule",
    description: """
    Mutes an ops alert rule's notifications for minutes (up to 30 days; 0 unmutes). The rule keeps evaluating and
    its incidents keep their states; only deliveries stop.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: RuleView,
    http: {:post, "/api/v1/orgs/:org_id/alert-rules/:id/mute"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().id,
          minutes: 60
        },
        output: Schemas.rule_example(%{muted_until: "2026-12-01T11:00:00Z"}),
        note: "mute for an hour"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    until = if input.minutes > 0, do: DateTime.add(DateTime.utc_now(), input.minutes * 60)

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, r} <- AlertRules.mute(target, input.id, until) do
      {:ok, Schemas.rule(r), %{muted_until: [nil, until]}}
    end
  end
end

defmodule Ket.Ops.AlertRules.Test do
  @moduledoc "Op `alert_rules.test` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesTestInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Schemas.rule_properties())
        |> Map.merge(%{
          id: %Schema{
            type: :string,
            description: "a saved rule (`alr_...`); other fields override it"
          },
          name: %Schema{type: :string, maxLength: 200, description: "default: preview"},
          points: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 24,
            description: "earlier windows for a preview chart (default 0)"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertRulesTestOutput",
      type: :object,
      properties: %{
        metric: %Schema{type: :string},
        aggregation: %Schema{type: :string},
        groups: %Schema{
          type: :array,
          description:
            "the value per group now, whether the condition holds and the state the rule would be in",
          items: %Schema{
            type: :object,
            properties: %{
              labels: %Schema{type: :object, additionalProperties: true},
              value: %Schema{type: :number},
              condition: %Schema{type: :boolean},
              state: %Schema{type: :string, enum: ["ok", "pending", "firing", "resolved"]}
            }
          }
        },
        series: %Schema{
          type: :array,
          description: "one point per window, oldest first, ending now",
          items: %Schema{
            type: :object,
            properties: %{
              at: %Schema{type: :string, format: :"date-time"},
              groups: %Schema{
                type: :array,
                items: %Schema{
                  type: :object,
                  properties: %{
                    labels: %Schema{type: :object, additionalProperties: true},
                    value: %Schema{type: :number}
                  }
                }
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "alert_rules.test",
    summary: "Preview an alert rule",
    description: """
    Evaluates a threshold rule now without saving it (the fields of alert_rules.create, or id of a saved rule plus
    changed fields): the metric value per group, whether the condition holds, and the state the rule would move
    to; points adds that many earlier windows for a preview chart. Reads analytics like the minute evaluator.
    """,
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/alert-rules/test"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          metric: "script.error_rate",
          op: ">",
          threshold: 5,
          group_by: ["script"],
          points: 1
        },
        output: %{
          metric: "script.error_rate",
          aggregation: "ratio",
          groups: [
            %{labels: %{"script" => "checkout-v2"}, value: 8.3, condition: true, state: "firing"}
          ],
          series: [
            %{
              at: "2026-12-01T09:55:00Z",
              groups: [%{labels: %{"script" => "checkout-v2"}, value: 2.0}]
            },
            %{
              at: "2026-12-01T10:00:00Z",
              groups: [%{labels: %{"script" => "checkout-v2"}, value: 8.3}]
            }
          ]
        },
        note: "preview a new rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Schemas.rule_attrs()
      |> Map.put_new(:name, "preview")
      |> then(&if(input.id, do: Map.put(&1, :id, input.id), else: &1))

    AlertRules.test_rule(opts[:target], attrs, points: input.points || 0)
  end
end

defmodule Ket.Ops.AlertIncidents.List do
  @moduledoc "Op `alert_incidents.list` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{IncidentView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsListInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Page.search_input("title"))
        |> Map.merge(%{
          state: %Schema{type: :string, enum: ["pending", "firing", "resolved"]},
          severity: Schemas.severity(),
          source: %Schema{
            type: :string,
            description: "ket_rule, crash_rule or an alert source kind"
          },
          rule_id: %Schema{type: :string}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsListOutput",
      type: :object,
      properties: %{incidents: %Schema{type: :array, items: IncidentView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "alert_incidents.list",
    summary: "List incidents",
    description: """
    Lists alert incidents newest first, paged: those of ops alert rules, crash alert rules and alert sources
    (Grafana, Alertmanager ... integrations). Org scope: instance incidents; project scope: the project's; with
    env_id: that environment's and the project's. Filters: state (pending, firing, resolved), severity, source,
    rule_id; q searches the title. Each has its labels, value, flapping flag, timestamps and ack.
    """,
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/alert-incidents"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, env_id: Schemas.ids().env_id, state: "firing"},
        output: %{incidents: [Schemas.incident_example()], next: nil},
        note: "what is firing"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = [
      state: input.state,
      severity: input.severity,
      source: input.source,
      rule_id: input.rule_id
    ]

    with {:ok, {rows, next}} <-
           AlertRules.list_incidents(opts[:target], Page.opts(input) ++ filters) do
      {:ok, %{incidents: Enum.map(rows, &Schemas.incident/1), next: next}}
    end
  end
end

defmodule Ket.Ops.AlertIncidents.Get do
  @moduledoc "Op `alert_incidents.get` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{IncidentView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsGetInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :id, %Schema{type: :string, description: "`inc_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_incidents.get",
    summary: "Get an incident",
    description:
      "Reads one alert incident with its last 50 notifications (integration, firing/resolved/repeat/summary/test, " <>
        "sent, failed with the error, suppressed or deferred by quiet hours).",
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: IncidentView,
    http: {:get, "/api/v1/orgs/:org_id/alert-incidents/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().incident_id
        },
        output: Schemas.incident_example(%{deliveries: [Schemas.delivery_example()]}),
        note: "one incident"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i, ds} <- AlertRules.get_incident(opts[:target], input.id),
         do: {:ok, Map.put(Schemas.incident(i), :deliveries, Enum.map(ds, &Schemas.delivery/1))}
  end
end

defmodule Ket.Ops.AlertIncidents.Ack do
  @moduledoc "Op `alert_incidents.ack` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{IncidentView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsAckInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :id, %Schema{type: :string, description: "`inc_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_incidents.ack",
    summary: "Acknowledge an incident",
    description:
      "Acknowledges an open incident: repeat notifications stop; the resolve notice still goes out.",
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: IncidentView,
    http: {:post, "/api/v1/orgs/:org_id/alert-incidents/:id/ack"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().incident_id
        },
        output:
          Schemas.incident_example(%{
            acked_by: "member:mem_01h455vb4pex5vsknk084sn02q",
            acked_at: "2026-12-01T10:07:00Z"
          }),
        note: "someone is on it"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Schemas.org_admin(actor, opts[:target]),
         {:ok, i} <- AlertRules.ack(opts[:target], input.id, Schemas.created_by(actor)) do
      {:ok, Schemas.incident(i), %{acked_by: [nil, i.acked_by]}}
    end
  end
end

defmodule Ket.Ops.AlertIncidents.Resolve do
  @moduledoc "Op `alert_incidents.resolve` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{IncidentView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsResolveInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :id, %Schema{type: :string, description: "`inc_...`"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_incidents.resolve",
    summary: "Resolve an incident",
    description: """
    Resolves an open incident by hand; routes that send resolves are told. A rule whose condition still holds opens
    a new incident at its next evaluation.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: IncidentView,
    http: {:post, "/api/v1/orgs/:org_id/alert-incidents/:id/resolve"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().incident_id
        },
        output:
          Schemas.incident_example(%{state: "resolved", resolved_at: "2026-12-01T10:20:00Z"}),
        note: "close it"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Schemas.org_admin(actor, opts[:target]),
         {:ok, i} <-
           AlertRules.resolve_incident(opts[:target], input.id, Schemas.created_by(actor)) do
      {:ok, Schemas.incident(i), %{state: [nil, "resolved"]}}
    end
  end
end

defmodule Ket.Ops.AlertIncidents.NotifyTest do
  @moduledoc "Op `alert_incidents.notify_test` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{DeliveryView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsNotifyTestInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: %Schema{type: :string, description: "`inc_...`"},
          integration: %Schema{
            type: :string,
            description: "send only through this integration (a name)"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertIncidentsNotifyTestOutput",
      type: :object,
      properties: %{deliveries: %Schema{type: :array, items: DeliveryView}}
    })
  end

  use Ket.Op,
    name: "alert_incidents.notify_test",
    summary: "Send a test notification",
    description: """
    Sends a test notification of an incident through one integration, or through every route of its rule, ignoring
    quiet hours. The deliveries are queued; their outcome shows on alert_incidents.get.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/alert-incidents/:id/notify-test"},
    risk: :write,
    confirm: :always,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          env_id: Schemas.ids().env_id,
          id: Schemas.ids().incident_id,
          integration: "ops-ntfy"
        },
        output: %{
          deliveries: [
            Schemas.delivery_example(%{
              transition: "test",
              status: "pending",
              attempts: 0,
              sent_at: nil
            })
          ]
        },
        note: "check a channel"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, ds} <- AlertRules.notify_test(opts[:target], input.id, input.integration) do
      {:ok, %{deliveries: Enum.map(ds, &Schemas.delivery/1)}, %{tested: [nil, input.id]}}
    end
  end
end

defmodule Ket.Ops.AlertSettings.Get do
  @moduledoc "Op `alert_settings.get` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{Schemas, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertSettingsGetInput",
      type: :object,
      properties: Schemas.scope_properties(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_settings.get",
    summary: "Get alert settings",
    description: """
    Reads the alert settings of exactly this scope (org, project or environment): default routes (used by rules
    without routes) and quiet hours (used by routes without their own). Unset fields fall back env → project → org.
    """,
    permission: "alerts:read",
    scope: :org,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/orgs/:org_id/alert-settings"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, project_id: Schemas.ids().project_id},
        output: %{
          scope: "project",
          default_routes: [Schemas.route_example()],
          quiet_hours: nil,
          updated_at: "2026-12-01T10:00:00Z"
        },
        note: "a project's defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, Schemas.settings(AlertRules.get_settings(opts[:target]))}
end

defmodule Ket.Ops.AlertSettings.Update do
  @moduledoc "Op `alert_settings.update` (12 §4.4)."
  alias Ket.AlertRules
  alias Ket.Ops.AlertRules.{Schemas, SettingsView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AlertSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          default_routes: Schemas.routes("routes of rules without their own (replaced whole)"),
          quiet_hours: Schemas.quiet_hours(),
          clear_quiet_hours: %Schema{
            type: :boolean,
            description: "remove this scope's quiet hours"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "alert_settings.update",
    summary: "Update alert settings",
    description: """
    Sets the default routes and/or quiet hours of this scope (org scope needs instance:admin). Omitted fields stay;
    clear_quiet_hours removes the quiet hours, default_routes [] empties the routes.
    """,
    permission: "alerts:write",
    scope: :org,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/orgs/:org_id/alert-settings"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          quiet_hours: %{tz: "Europe/Rome", from: "22:00", to: "07:00", mode: "defer"}
        },
        output: %{
          scope: "project",
          default_routes: [Schemas.route_example()],
          quiet_hours: %{
            "tz" => "Europe/Rome",
            "days" => ~w(mon tue wed thu fri sat sun),
            "from" => "22:00",
            "to" => "07:00",
            "mode" => "defer",
            "except_severity" => ["critical"]
          },
          updated_at: "2026-12-01T10:00:00Z"
        },
        note: "quiet nights, summarized in the morning"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    attrs =
      %{default_routes: input.default_routes, quiet_hours: input.quiet_hours}
      |> Map.reject(fn {_k, v} -> is_nil(v) end)
      |> then(&if(input.clear_quiet_hours, do: Map.put(&1, :quiet_hours, nil), else: &1))

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, s} <- AlertRules.update_settings(target, attrs) do
      {:ok, Schemas.settings(s),
       %{default_routes: [nil, s.default_routes], quiet_hours: [nil, s.quiet_hours]}}
    end
  end
end
