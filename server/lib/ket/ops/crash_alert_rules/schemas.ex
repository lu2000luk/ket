defmodule Ket.Ops.CrashAlertRules.RuleView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @obj %Schema{type: :object, additionalProperties: true}

  # the writable fields, shared by create (name, conditions, actions required) and update
  @input_fields %{
    name: %Schema{type: :string, minLength: 1, maxLength: 200},
    match: %Schema{
      type: :string,
      enum: ~w(any all),
      description: "any (default) or all conditions"
    },
    conditions: %Schema{
      type: :array,
      items: @obj,
      description:
        "1..10 of {type: new_issue | regression | issue_escalating}, {type: frequency | users, count, window_s 60..86400}, {type: priority_at_least, priority 1..5}"
    },
    filters: %Schema{
      type: :array,
      items: @obj,
      description:
        "≤ 20, all must hold: {type: level|client|release, in: [...]}, {type: tag, key, value}, {type: handled, value}"
    },
    actions: %Schema{
      type: :array,
      items: @obj,
      description:
        "1..10 of discord {url|url_secret, mention?, attach?}, slack {url|url_secret} or {token_secret, channel}, email {to}, webhook {url|url_secret, secret?}, pagerduty {routing_key_secret, severity?}, msteams {url|url_secret}, integration {integration (a notification_channel integration name)}, script {script (slug), job} (runs the script's jobs.run:<job> handler with the alert as the job args)"
    },
    action_interval_s: %Schema{
      type: :integer,
      minimum: 60,
      maximum: 604_800,
      description: "default 1800"
    },
    digest: %Schema{
      type: :string,
      nullable: true,
      enum: ~w(hour day week),
      description: "email actions send a digest of new issues per window instead"
    },
    enabled: %Schema{type: :boolean}
  }

  @doc false
  def input_fields, do: @input_fields

  OpenApiSpex.schema(%{
    title: "CrashAlertRule",
    type: :object,
    properties:
      Map.merge(@input_fields, %{
        id: %Schema{type: :string, description: "`alr_` id"},
        env_id: %Schema{type: :string},
        digest_sent_at: %Schema{type: :string, format: :"date-time", nullable: true},
        created_by: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      })
  })

  @doc false
  def render(r),
    do: %{
      id: r.id,
      env_id: r.env_id,
      name: r.name,
      match: r.match,
      conditions: r.conditions,
      filters: r.filters,
      actions: r.actions,
      action_interval_s: r.action_interval_s,
      digest: r.digest,
      digest_sent_at: r.digest_sent_at,
      enabled: r.enabled,
      created_by: r.created_by,
      inserted_at: r.inserted_at,
      updated_at: r.updated_at
    }

  @doc false
  def example,
    do: %{
      id: "alr_01h455vb4pex5vsknk084sn02q",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      name: "Server crashes",
      match: "any",
      conditions: [%{"type" => "new_issue"}, %{"type" => "priority_at_least", "priority" => 5}],
      filters: [%{"type" => "client", "in" => ["server"]}],
      actions: [
        %{
          "type" => "discord",
          "url_secret" => "alertsWebhook",
          "mention" => "everyone",
          "attach" => true
        }
      ],
      action_interval_s: 1800,
      digest: nil,
      digest_sent_at: "2026-11-21T10:00:00Z",
      enabled: true,
      created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
      inserted_at: "2026-11-21T10:00:00Z",
      updated_at: "2026-11-21T10:00:00Z"
    }

  @doc false
  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
end
