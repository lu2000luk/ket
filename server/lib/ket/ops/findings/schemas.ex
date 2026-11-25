defmodule Ket.Ops.Findings.Item do
  @moduledoc false
  # the findings.* output shape (07 §8.2)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Finding",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`fnd_` id"},
      env_id: %Schema{type: :string},
      family: %Schema{
        type: :string,
        enum: ~w(event_volume dau crash new_issues ai_cost ai_errors script_errors srm)
      },
      metric: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "{event} | {issue_id} | {model_alias} | {deployment_id} | {experiment} | {metric}"
      },
      window_start: %Schema{type: :string, format: :"date-time"},
      window_end: %Schema{type: :string, format: :"date-time"},
      observed: %Schema{type: :number},
      baseline: %Schema{type: :number, description: "median of the same window over 6 weeks"},
      score: %Schema{type: :number, description: "robust z score (srm: -log10 p)"},
      severity: %Schema{type: :string, enum: ~w(info warning critical)},
      facts: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "history, mad, z, relative_change, top 3 contributors {dimension, value, share}"
      },
      summary: %Schema{type: :string, nullable: true, description: "generated explanation"},
      status: %Schema{type: :string, enum: ~w(open acknowledged dismissed resolved)},
      dedup_key: %Schema{type: :string},
      notified_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "fnd_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          family: "event_volume",
          metric: %{"event" => "checkout_started"},
          window_start: "2026-11-23T10:00:00.000000Z",
          window_end: "2026-11-23T11:00:00.000000Z",
          observed: 12.0,
          baseline: 410.0,
          score: -21.3,
          severity: "critical",
          facts: %{
            "history" => [400, 405, 410, 415, 420, 398],
            "contributors" => [%{"dimension" => "os", "value" => "iOS", "share" => 0.82}]
          },
          summary:
            "checkout_started fell to 12 against a baseline of 410. iOS explains most of the drop.",
          status: "open",
          dedup_key: "event_volume:event=checkout_started:2026-11-23T10:00:00.000000Z",
          notified_at: nil,
          inserted_at: "2026-11-23T11:07:00.000000Z",
          updated_at: "2026-11-23T11:07:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Findings.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "FindingsSettings",
    type: :object,
    properties: %{
      anomalies_enabled: %Schema{
        type: :boolean,
        description: "anomaly detection runs in this env"
      },
      anomalies_source: %Schema{
        type: :string,
        enum: ["env", "default"],
        description: "default: on for production envs, off for the others (OD-69)"
      },
      notify: %Schema{
        type: :boolean,
        description: "project: send new findings to channels (default false)"
      },
      min_severity: %Schema{type: :string, enum: ~w(info warning critical)},
      channels: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}
    }
  })

  @doc false
  def view(s),
    do: %{
      anomalies_enabled: s["anomalies_enabled"],
      anomalies_source: s["anomalies_source"],
      notify: s["notify"],
      min_severity: s["min_severity"],
      channels: s["channels"]
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          anomalies_enabled: true,
          anomalies_source: "default",
          notify: false,
          min_severity: "warning",
          channels: []
        },
        over
      )
end
