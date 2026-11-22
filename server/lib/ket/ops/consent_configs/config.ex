defmodule Ket.Ops.ConsentConfigs.Config do
  @moduledoc "Output of the `consent_configs.*` Ops: an env's consent config (06 §5.3.1, §5.3.3, §5.3.5)."
  require OpenApiSpex
  alias Ket.Compliance.Consent
  alias Ket.Ops.ConsentConfigs.Banner
  alias OpenApiSpex.Schema

  @modes ["opt_in", "opt_out", "cookieless"]

  OpenApiSpex.schema(%{
    title: "ConsentConfig",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      mode: %Schema{type: :string, enum: ["auto" | @modes]},
      enforcement: %Schema{type: :string, enum: ["strict", "trust_sdk"]},
      region_overrides: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string, enum: @modes},
        description: "the env's own region → mode entries"
      },
      region_map: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string, enum: @modes},
        description:
          "the effective map of `auto`: the defaults with the overrides applied; `*` is every other region"
      },
      banner: Banner.schema()
    }
  })

  @doc false
  def view(env) do
    c = Consent.from_settings(env.settings)

    %{
      env_id: env.id,
      mode: Atom.to_string(c.mode),
      enforcement: Atom.to_string(c.enforcement),
      region_overrides: Consent.stored(env.settings)["region_map"] || %{},
      region_map: Map.new(c.region_map, fn {k, v} -> {k, Atom.to_string(v)} end),
      banner: c.banner
    }
  end
end
