defmodule Ket.Ops.ConsentConfigs.Banner do
  @moduledoc false
  # the banner part of the `consent_configs.*` schemas; its own module so the schemas can call it at compile time
  alias Ket.Compliance.Banner
  alias OpenApiSpex.Schema

  @doc "The banner config schema (06 §5.3.5); `input?` true is the writable form (no `version`)."
  def schema(input? \\ false) do
    props = %{
      layout: %Schema{type: :string, enum: ["bar", "box", "modal"]},
      purposes: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: Banner.purposes()},
        description: "the purposes the settings layer lists"
      },
      texts: %Schema{
        type: :object,
        description:
          "locale (`en`, `pt-BR`) → text key → string (at most 2000 bytes); keys: " <>
            Enum.join(Banner.text_keys(), ", "),
        additionalProperties: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, maxLength: 2000}
        }
      },
      default_locale: %Schema{type: :string, maxLength: 35},
      links: %Schema{
        type: :object,
        description: "`privacy_policy`, `cookie_policy`, `imprint`: http(s) URLs",
        additionalProperties: %Schema{type: :string, maxLength: 2048}
      },
      show_only_opt_in: %Schema{
        type: :boolean,
        description: "show the banner only where the applied mode is opt_in"
      },
      policy_version: %Schema{
        type: :string,
        nullable: true,
        maxLength: 64,
        description: "privacy-policy version; a decision for another version re-prompts"
      },
      reprompt_days: %Schema{type: :integer, minimum: 1, maximum: 3650}
    }

    if input?,
      do: %Schema{type: :object, properties: props, additionalProperties: false},
      else: %Schema{
        type: :object,
        properties:
          Map.put(props, :version, %Schema{
            type: :string,
            description: "derived from the config; recorded as banner_version"
          })
      }
  end
end
