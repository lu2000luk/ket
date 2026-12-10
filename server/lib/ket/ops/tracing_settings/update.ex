defmodule Ket.Ops.TracingSettings.Update do
  @moduledoc "Op `tracing_settings.update` (21 §6.1): change an environment's zero-config SDK tracing settings."

  alias Ket.Ingest.EnvConfig
  alias Ket.Ops.TracingSettings.Settings
  alias Ket.Otel.Tracing

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.TracingSettings.Settings
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "TracingSettingsUpdateInput",
      type: :object,
      properties:
        Map.put(
          Settings.fields(),
          :env_id,
          %Schema{type: :string, description: "Environment id (`env_...`)"}
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "tracing_settings.update",
    summary: "Change an environment's SDK tracing settings",
    description: """
    Changes the zero-config tracing settings the browser and mobile SDKs read from GET /f/v1/bootstrap; omitted
    fields are kept and the browser and mobile maps merge switch by switch. enabled turns tracing on in every
    installed SDK without a code change (an app can still opt out with tracing: false). sample (0..1) traces that
    share of sessions; 0.1 suits production. propagate_origins lists at most 50 origins whose requests get a
    traceparent header (self, https://api.example.com, https://*.example.com); third-party origins need CORS for
    traceparent, so none is added implicitly. Applies within seconds on every edge node.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/tracing-settings"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          enabled: true,
          sample: 0.1,
          propagate_origins: ["self", "https://api.example.com"]
        },
        output:
          Settings.example("env_01h455vb4pex5vsknk084sn02q", %{
            "enabled" => true,
            "sample" => 0.1,
            "propagate_origins" => ["self", "https://api.example.com"]
          }),
        note: "trace 10% of sessions and propagate to the app's API"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    given = input |> Ket.Op.params() |> Map.delete(:env_id) |> stringify()
    stored = (env.settings || %{})["tracing"] || %{}
    old = Tracing.effective(stored)

    with {:ok, new} <- validate(stored, given),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "tracing", new)
           }) do
      EnvConfig.changed(env.id)
      {:ok, Settings.view(env), %{tracing: [old, new]}}
    end
  end

  defp validate(stored, given) do
    case Tracing.merge(stored, given) do
      {:ok, _} = ok -> ok
      {:error, msg} -> {:error, Ket.Error.new(:invalid_input, msg)}
    end
  end

  defp stringify(m) when is_map(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(v), do: v
end
