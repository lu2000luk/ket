defmodule Ket.Ops.TracingSettings.Get do
  @moduledoc "Op `tracing_settings.get` (21 §6.1): an environment's zero-config SDK tracing settings."

  alias Ket.Ops.TracingSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "TracingSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "tracing_settings.get",
    summary: "Read an environment's SDK tracing settings",
    description: """
    Reads the zero-config tracing settings the browser and mobile SDKs receive on GET /f/v1/bootstrap: enabled
    (default false), sample (share of sessions traced, default 1.0), propagate_origins (origins whose requests get a
    traceparent header; self is the page's own origin, Ket's own host is always included), the per-platform switches
    browser (page_load, fetch, xhr, routes, vitals, interactions, long_tasks, resources) and mobile (app_start,
    screens, http, frames), and event_trace_ids (events tracked inside a span carry $trace_id and $span_id). SDK spans
    reach the OTLP receiver with the SDK's key and never while the user has not consented to analytics.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/tracing_settings"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example("env_01h455vb4pex5vsknk084sn02q"),
        note: "the defaults: tracing off"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end
