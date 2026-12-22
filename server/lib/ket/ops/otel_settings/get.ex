defmodule Ket.Ops.OtelSettings.Get do
  @moduledoc "Op `otel_settings.get` (12 §6.2): an environment's OTLP receiver settings."

  alias Ket.Ops.OtelSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "otel_settings.get",
    summary: "Read an environment's OpenTelemetry (OTLP) receiver settings",
    description: """
    Reads how the edge's OTLP/HTTP receiver (POST /otlp/v1/traces, /logs, /metrics; protobuf or JSON) treats this
    environment: enabled, accept_publishable_keys (publishable keys may send traces and logs, never metrics), store
    (all, or forward_only: received items only go to the forward rules' destinations, nothing is kept in Ket) and
    the limits with their defaults: max_items per request (10000), max_attributes per item (128),
    max_attribute_value_bytes (4096), max_log_body_bytes (65536), max_span_events (128), max_span_links (128) and
    max_series_per_metric (10000), plus federation_cache_s (30: seconds a federated obs.query answer is cached),
    max_forward_rules per destination (32) and max_forward_destinations (20).
    Items over a limit are rejected and counted in the OTLP partial_success answer.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/otel-settings"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example("env_01h455vb4pex5vsknk084sn02q"),
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end
