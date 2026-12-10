defmodule Ket.Ops.AlertRules.Schemas do
  @moduledoc false
  # shared inputs, views, checks and examples of the `alert_rules.*`, `alert_incidents.*` and `alert_settings.*`
  # Ops (12 §4)
  alias Ket.AlertRules.{Delivery, Incident, Rule, Settings}
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    id: "alr_01h455vb4pex5vsknk084sn02q",
    incident_id: "inc_01h455vb4pex5vsknk084sn02q",
    delivery_id: "ald_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def scope_properties,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
      project_id: %Schema{
        type: :string,
        description: "Project id (`prj_...`): project scope; absent = org scope (instance rules)"
      },
      env_id: %Schema{type: :string, description: "an environment (`env_...`) of the project"}
    }

  @severity %Schema{type: :string, enum: ["critical", "error", "warning", "info"]}
  def severity, do: @severity

  def quiet_hours,
    do: %Schema{
      type: :object,
      nullable: true,
      description:
        "a recurring window: from/to HH:MM in tz (from > to spans midnight), days mon..sun; suppress drops " <>
          "notifications, defer sends one summary when it ends; except_severity (default [critical]) goes through",
      properties: %{
        tz: %Schema{type: :string, description: "IANA zone, default Etc/UTC"},
        days: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: ~w(mon tue wed thu fri sat sun)}
        },
        from: %Schema{type: :string, pattern: "^[0-2][0-9]:[0-5][0-9]$"},
        to: %Schema{type: :string, pattern: "^[0-2][0-9]:[0-5][0-9]$"},
        mode: %Schema{type: :string, enum: ["suppress", "defer"]},
        except_severity: %Schema{type: :array, items: @severity}
      }
    }

  def routes(description),
    do: %Schema{
      type: :array,
      maxItems: 10,
      description: description,
      items: %Schema{
        type: :object,
        properties: %{
          integration: %Schema{
            type: :string,
            description: "name of a notification_channel or alert_sink integration"
          },
          min_severity: %{@severity | description: "default warning"},
          notify_resolved: %Schema{
            type: :boolean,
            nullable: true,
            description: "send resolves (default: only to channels that resolve natively)"
          },
          quiet_hours: quiet_hours()
        },
        required: [:integration]
      }
    }

  def rule_properties,
    do: %{
      name: %Schema{type: :string, maxLength: 200},
      kind: %Schema{
        type: :string,
        enum: ["threshold", "event"],
        description:
          "threshold (default): a metric over a window; event: an event metric fires on each event"
      },
      metric: %Schema{type: :string, description: "a key of alert_rules.metrics"},
      filters: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "the metric's filters: value or list of values; * globs (script: \"checkout-*\"); event.custom: " <>
            "event (required), property (numeric, for sum/avg/min/max/p95), prop.<key> (a property value); " <>
            "krm.*: monitor, profile, any label; krm.metric: metric (required); krm.buffer: measure; " <>
            "event rules: subject"
      },
      aggregation: %Schema{
        type: :string,
        description: "one of the metric's aggregations (default its default)"
      },
      op: %Schema{type: :string, enum: Rule.ops()},
      threshold: %Schema{type: :number},
      window_s: %Schema{type: :integer, minimum: 60, maximum: 86_400, description: "default 300"},
      for_s: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 86_400,
        description: "pending this long before firing (default 0: fire at once)"
      },
      resolve_after: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 60,
        description: "clean evaluations before resolving (default 2)"
      },
      no_data: %Schema{
        type: :string,
        enum: ["keep", "ok", "alert"],
        description:
          "what a window without data counts as (default keep; krm.metric: alert, kept while the monitor is offline)"
      },
      group_by: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the metric's group-by keys: one incident per group"
      },
      severity: %{@severity | description: "default warning"},
      routes: routes("where it notifies; empty uses the scope's default routes (alert_settings)"),
      repeat_interval_s: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 604_800,
        description:
          "re-notify a firing, unacked incident (default 14400; 0 never; else at least 300)"
      },
      enabled: %Schema{type: :boolean}
    }

  # -- views ----------------------------------------------------------------------------------------------------------

  def rule(%Rule{} = r),
    do: %{
      id: r.id,
      scope: to_string(Rule.level(r)),
      org_id: r.org_id,
      project_id: r.project_id,
      env_id: r.env_id,
      name: r.name,
      kind: to_string(r.kind),
      metric: r.metric,
      filters: r.filters || %{},
      aggregation: r.aggregation,
      op: r.op,
      threshold: r.threshold,
      window_s: r.window_s,
      for_s: r.for_s,
      resolve_after: r.resolve_after,
      no_data: to_string(r.no_data),
      group_by: r.group_by || [],
      severity: r.severity,
      routes: r.routes || [],
      repeat_interval_s: r.repeat_interval_s,
      muted_until: r.muted_until,
      enabled: r.enabled,
      seeded: r.seeded,
      created_by: r.created_by,
      inserted_at: r.inserted_at,
      updated_at: r.updated_at
    }

  def incident(%Incident{} = i),
    do: %{
      id: i.id,
      rule_id: i.rule_id,
      source: i.source,
      integration_id: i.integration_id,
      org_id: i.org_id,
      project_id: i.project_id,
      env_id: i.env_id,
      dedup_key: i.dedup_key,
      state: to_string(i.state),
      severity: i.severity,
      title: i.title,
      summary: i.summary,
      labels: i.labels || %{},
      value: i.value,
      flapping: i.flapping,
      started_at: i.started_at,
      firing_at: i.firing_at,
      resolved_at: i.resolved_at,
      last_eval_at: i.last_eval_at,
      last_notified_at: i.last_notified_at,
      acked_by: i.acked_by,
      acked_at: i.acked_at
    }

  def delivery(%Delivery{} = d),
    do: %{
      id: d.id,
      integration: d.integration,
      transition: to_string(d.transition),
      status: to_string(d.status),
      error: d.error,
      attempts: d.attempts,
      sent_at: d.sent_at,
      inserted_at: d.inserted_at
    }

  def settings(%Settings{} = s),
    do: %{
      scope: scope(s),
      default_routes: s.default_routes || [],
      quiet_hours: s.quiet_hours,
      updated_at: s.updated_at
    }

  defp scope(%Settings{project_id: nil}), do: "org"
  defp scope(%Settings{env_id: nil}), do: "project"
  defp scope(_s), do: "environment"

  # -- checks ---------------------------------------------------------------------------------------------------------

  @doc false
  # instance rules, org incidents and org settings (the `/admin/alerts` page) are for instance admins (12 §4.4)
  def org_admin(actor, %{project_id: nil} = target) do
    if Ket.Authz.can?(actor, "instance:admin", target),
      do: :ok,
      else:
        {:error,
         Ket.Error.new(:forbidden, "instance alert rules need instance:admin", %{
           permission: "instance:admin"
         })}
  end

  def org_admin(_actor, _target), do: :ok

  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  # the writable rule fields of an Op input; nil means "not given"
  def rule_attrs(input) do
    input
    |> Map.from_struct()
    |> Map.take(Map.keys(rule_properties()))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new(fn
      {:filters, f} -> {:filters, Map.new(f, fn {k, v} -> {to_string(k), v} end)}
      kv -> kv
    end)
  end

  # -- examples -------------------------------------------------------------------------------------------------------

  def route_example,
    do: %{
      "integration" => "ops-ntfy",
      "min_severity" => "warning",
      "notify_resolved" => true,
      "quiet_hours" => nil
    }

  def rule_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.id,
          scope: "environment",
          org_id: @ids.org_id,
          project_id: @ids.project_id,
          env_id: @ids.env_id,
          name: "Checkout script errors",
          kind: "threshold",
          metric: "script.error_rate",
          filters: %{"script" => "checkout-*"},
          aggregation: "ratio",
          op: ">",
          threshold: 5,
          window_s: 300,
          for_s: 120,
          resolve_after: 2,
          no_data: "keep",
          group_by: ["script"],
          severity: "error",
          routes: [route_example()],
          repeat_interval_s: 14_400,
          muted_until: nil,
          enabled: true,
          seeded: false,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-01T10:00:00Z",
          updated_at: "2026-12-01T10:00:00Z"
        },
        extra
      )

  def incident_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.incident_id,
          rule_id: @ids.id,
          source: "ket_rule",
          integration_id: nil,
          org_id: @ids.org_id,
          project_id: @ids.project_id,
          env_id: @ids.env_id,
          dedup_key: "#{@ids.id}|script=checkout-v2",
          state: "firing",
          severity: "error",
          title: "Checkout script errors · script=checkout-v2",
          summary: "ratio script.error_rate = 8.3 % (> 5) over 5 min",
          labels: %{"script" => "checkout-v2"},
          value: 8.3,
          flapping: false,
          started_at: "2026-12-01T10:00:00Z",
          firing_at: "2026-12-01T10:02:00Z",
          resolved_at: nil,
          last_eval_at: "2026-12-01T10:06:00Z",
          last_notified_at: "2026-12-01T10:02:00Z",
          acked_by: nil,
          acked_at: nil
        },
        extra
      )

  def delivery_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.delivery_id,
          integration: "ops-ntfy",
          transition: "firing",
          status: "sent",
          error: nil,
          attempts: 1,
          sent_at: "2026-12-01T10:02:01Z",
          inserted_at: "2026-12-01T10:02:00Z"
        },
        extra
      )
end

defmodule Ket.Ops.AlertRules.RuleView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AlertRules.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AlertRule",
    type: :object,
    properties:
      Map.merge(Schemas.rule_properties(), %{
        id: %Schema{type: :string, description: "`alr_...`"},
        scope: %Schema{type: :string, enum: ["org", "project", "environment"]},
        org_id: %Schema{type: :string},
        project_id: %Schema{type: :string, nullable: true},
        env_id: %Schema{type: :string, nullable: true},
        aggregation: %Schema{type: :string, nullable: true},
        op: %Schema{type: :string, nullable: true},
        threshold: %Schema{type: :number, nullable: true},
        muted_until: %Schema{type: :string, format: :"date-time", nullable: true},
        seeded: %Schema{type: :boolean, description: "one of the default rules"},
        created_by: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      })
  })
end

defmodule Ket.Ops.AlertRules.IncidentView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AlertRules.Schemas
  alias OpenApiSpex.Schema

  @ts %Schema{type: :string, format: :"date-time", nullable: true}

  OpenApiSpex.schema(%{
    title: "AlertIncident",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`inc_...`"},
      rule_id: %Schema{type: :string, nullable: true},
      source: %Schema{
        type: :string,
        description: "ket_rule, crash_rule, or the integration kind of an alert source"
      },
      integration_id: %Schema{type: :string, nullable: true},
      org_id: %Schema{type: :string},
      project_id: %Schema{type: :string, nullable: true},
      env_id: %Schema{type: :string, nullable: true},
      dedup_key: %Schema{type: :string},
      state: %Schema{type: :string, enum: ["pending", "firing", "resolved"]},
      severity: Schemas.severity(),
      title: %Schema{type: :string},
      summary: %Schema{type: :string, nullable: true},
      labels: %Schema{type: :object, additionalProperties: true},
      value: %Schema{type: :number, nullable: true},
      flapping: %Schema{type: :boolean},
      started_at: %Schema{type: :string, format: :"date-time"},
      firing_at: @ts,
      resolved_at: @ts,
      last_eval_at: @ts,
      last_notified_at: @ts,
      acked_by: %Schema{type: :string, nullable: true},
      acked_at: @ts,
      deliveries: %Schema{
        type: :array,
        description: "the last 50 notifications (alert_incidents.get only)",
        items: Ket.Ops.AlertRules.DeliveryView
      }
    }
  })
end

defmodule Ket.Ops.AlertRules.DeliveryView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AlertDelivery",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`ald_...`"},
      integration: %Schema{type: :string},
      transition: %Schema{
        type: :string,
        enum: ["firing", "resolved", "repeat", "summary", "test"]
      },
      status: %Schema{
        type: :string,
        enum: ["pending", "sent", "failed", "suppressed", "deferred", "summarized"]
      },
      error: %Schema{type: :string, nullable: true},
      attempts: %Schema{type: :integer},
      sent_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.AlertRules.SettingsView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AlertRules.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AlertSettings",
    type: :object,
    properties: %{
      scope: %Schema{type: :string, enum: ["org", "project", "environment"]},
      default_routes: Schemas.routes("routes of rules without their own"),
      quiet_hours: Schemas.quiet_hours(),
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end
