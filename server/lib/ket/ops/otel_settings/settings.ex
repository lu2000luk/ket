defmodule Ket.Ops.OtelSettings.Settings do
  @moduledoc false
  # the OTLP receiver settings shared by `otel_settings.get` and `otel_settings.update` (12 §6.2)

  require OpenApiSpex
  alias Ket.Otel.Settings, as: Stored
  alias OpenApiSpex.Schema

  @doc false
  # sobelow_skip ["DOS.StringToAtom"]
  # the fixed setting keys of Ket.Otel.Settings, at compile time (the input schema), never request data
  def limit_schemas,
    do:
      Map.new(Stored.limits(), fn {k, d, lo, hi} ->
        {String.to_atom(k),
         %Schema{type: :integer, minimum: lo, maximum: hi, description: "default #{d}"}}
      end)

  OpenApiSpex.schema(%{
    title: "OtelSettings",
    type: :object,
    properties:
      Map.merge(
        %{
          env_id: %Schema{type: :string},
          endpoint: %Schema{
            type: :string,
            description: "OTLP/HTTP base path on the edge: <edge>/otlp/v1/{traces,logs,metrics}"
          },
          enabled: %Schema{type: :boolean},
          accept_publishable_keys: %Schema{type: :boolean},
          store: %Schema{
            type: :string,
            enum: Stored.stores(),
            description: "forward_only: received items are forwarded and not kept"
          }
        },
        Map.new(Stored.limits(), fn {k, d, _, _} ->
          {String.to_atom(k), %Schema{type: :integer, description: "default #{d}"}}
        end)
      )
  })

  @doc false
  def example(env_id, overrides \\ %{}) do
    Stored.defaults()
    |> Map.merge(overrides)
    |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
    |> Map.merge(%{env_id: env_id, endpoint: "/otlp"})
  end

  @doc false
  def view(env),
    do: example(env.id, Stored.effective((env.settings || %{})["otel"]))
end
