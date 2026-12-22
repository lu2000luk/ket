defmodule Ket.Ops.OtelSettings.Update do
  @moduledoc "Op `otel_settings.update` (12 §6.2): change an environment's OTLP receiver settings."

  alias Ket.Ingest.EnvConfig
  alias Ket.Ops.OtelSettings.Settings
  alias Ket.Otel.Forward
  alias Ket.Otel.Settings, as: Stored
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.OtelSettings.Settings

    OpenApiSpex.schema(%{
      title: "OtelSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            enabled: %Schema{
              type: :boolean,
              description: "false answers 403 to every OTLP request"
            },
            accept_publishable_keys: %Schema{
              type: :boolean,
              description: "false limits OTLP traces and logs to secret keys"
            },
            store: %Schema{
              type: :string,
              enum: Ket.Otel.Settings.stores(),
              description: "forward_only: keep nothing, only forward (needs a forward rule)"
            }
          },
          Settings.limit_schemas()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "otel_settings.update",
    summary: "Change an environment's OpenTelemetry (OTLP) receiver settings",
    description: """
    Changes how the edge's OTLP/HTTP receiver treats this environment; omitted fields are kept. enabled: false
    refuses every OTLP request (403). accept_publishable_keys: false limits traces and logs to secret keys. Limits:
    max_items per request (1..50000), max_attributes per item (1..1024), max_attribute_value_bytes (64..65536),
    max_log_body_bytes (256..1048576), max_span_events and max_span_links (0..1024), max_series_per_metric
    (1..1000000; new series past it are rejected with the ingestion warning otel_series_limit),
    federation_cache_s (0..600 seconds a federated obs.query answer is cached; 0 off), max_forward_rules per
    destination (1..200), max_forward_destinations (1..100). store: forward_only keeps no received telemetry in Ket
    and only sends it on; it needs an enabled forward rule whose destination is on (forward_rules.create);
    `warnings` names the signals no rule takes. Traces, logs, metric charts and alerts on received telemetry then
    have no new data. Applies within seconds on every edge node; stored telemetry is not rewritten.
    """,
    permission: "events:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/otel-settings"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", max_series_per_metric: 50_000},
        output:
          Settings.example("env_01h455vb4pex5vsknk084sn02q", %{"max_series_per_metric" => 50_000}),
        note: "allow more series per metric"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    params = Ket.Op.params(input)
    stored = (env.settings || %{})["otel"] || %{}
    old = Stored.effective(stored)

    given =
      for k <- Stored.keys(), Map.has_key?(params, String.to_existing_atom(k)), into: %{} do
        {k, Map.fetch!(params, String.to_existing_atom(k))}
      end

    new = Stored.effective(Map.merge(stored, given))

    with :ok <- forwardable(old, new, opts[:target]),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "otel", new)
           }) do
      EnvConfig.changed(env.id)
      {:ok, Settings.view(env), %{otel: [old, new]}}
    end
  end

  # nothing stored and nothing forwarded would lose everything
  defp forwardable(%{"store" => same}, %{"store" => same}, _target), do: :ok

  defp forwardable(_old, %{"store" => "forward_only"}, target),
    do: Forward.forward_only_ok(target)

  defp forwardable(_old, _new, _target), do: :ok
end
