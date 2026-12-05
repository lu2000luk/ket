defmodule Ket.Ops.Crashes.Occurrence do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields %{
    id: %Schema{type: :string, description: "the event id (UUID)"},
    ts: %Schema{type: :string, format: :"date-time", description: "crash time (skew-corrected)"},
    received_at: %Schema{type: :string, format: :"date-time"},
    release: %Schema{type: :string},
    platform: %Schema{type: :string},
    level: %Schema{type: :string},
    handled: %Schema{type: :boolean},
    exception_type: %Schema{type: :string, description: "the outermost exception's type"},
    message: %Schema{type: :string},
    os: %Schema{type: :string},
    os_version: %Schema{type: :string},
    device_model: %Schema{type: :string},
    app_version: %Schema{type: :string},
    distinct_id: %Schema{
      type: :string,
      nullable: true,
      description: "app user id or anonymous id; null without pii:read"
    },
    user_id: %Schema{type: :string, description: "Ket person id (UUID)"},
    session_id: %Schema{type: :string},
    identity_verified: %Schema{type: :boolean},
    issue_id: %Schema{
      type: :string,
      nullable: true,
      description: "`iss_` id; null for occurrences ingested before grouping"
    },
    priority: %Schema{type: :integer, description: "occurrence priority 1..5 (0 before grouping)"},
    trace_id: %Schema{
      type: :string,
      nullable: true,
      description: "the OpenTelemetry trace id the SDK sent (otel_traces.get)"
    }
  }

  @doc false
  def fields, do: @fields

  OpenApiSpex.schema(%{title: "CrashOccurrence", type: :object, properties: @fields})
end

defmodule Ket.Ops.Crashes.OccurrenceDetail do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Crashes.Occurrence
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashOccurrenceDetail",
    type: :object,
    properties:
      Map.put(Occurrence.fields(), :payload, %Schema{
        type: :object,
        description:
          "the normalized crash event (06 §2.2.2): exception, threads, breadcrumbs, contexts, tags, " <>
            "user (ids null without pii:read), attachments",
        additionalProperties: true
      })
  })
end
