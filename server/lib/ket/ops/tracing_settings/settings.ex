defmodule Ket.Ops.TracingSettings.Settings do
  @moduledoc false
  # the SDK tracing settings shared by `tracing_settings.get` and `tracing_settings.update` (21 §6.1)

  require OpenApiSpex
  alias Ket.Otel.Tracing
  alias OpenApiSpex.Schema

  @doc false
  # sobelow_skip ["DOS.StringToAtom"]
  # the fixed switch names of Ket.Otel.Tracing, at compile time (the schema), never request data
  def part_schema(part),
    do: %Schema{
      type: :object,
      properties:
        Map.new(Tracing.parts(part), fn {k, d} ->
          {String.to_atom(k), %Schema{type: :boolean, description: "default #{d}"}}
        end),
      additionalProperties: false
    }

  @doc false
  def fields,
    do: %{
      enabled: %Schema{
        type: :boolean,
        description: "the SDKs record spans (default false); consent still applies"
      },
      sample: %Schema{
        type: :number,
        minimum: 0,
        maximum: 1,
        description: "share of sessions traced (default 1.0)"
      },
      propagate_origins: %Schema{
        type: :array,
        maxItems: Tracing.max_origins(),
        items: %Schema{type: :string},
        description:
          "origins whose requests get traceparent: self, https://api.example.com, https://*.example.com"
      },
      browser: part_schema(:browser),
      mobile: part_schema(:mobile),
      event_trace_ids: %Schema{
        type: :boolean,
        description: "events tracked inside a span carry $trace_id and $span_id (default true)"
      }
    }

  OpenApiSpex.schema(%{
    title: "TracingSettings",
    type: :object,
    properties: Map.merge(%{env_id: %Schema{type: :string}}, fields()),
    required: [
      :env_id,
      :enabled,
      :sample,
      :propagate_origins,
      :browser,
      :mobile,
      :event_trace_ids
    ]
  })

  @doc false
  def example(env_id, overrides \\ %{}) do
    Tracing.defaults()
    |> Map.merge(overrides)
    |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
    |> Map.put(:env_id, env_id)
  end

  @doc false
  def view(env), do: example(env.id, Tracing.effective((env.settings || %{})["tracing"]))
end
