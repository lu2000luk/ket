defmodule Ket.Ops.RetentionPolicies.Policy do
  @moduledoc "One retention policy of the `retention_policies.*` Ops (06 §5.5.1)."
  require OpenApiSpex
  alias Ket.Compliance.Retention
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RetentionPolicy",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      data_kind: %Schema{type: :string, enum: Retention.names()},
      days: %Schema{
        type: :integer,
        nullable: true,
        description:
          "effective retention in days; for user_kv and computed: days without a write; null = off"
      },
      default_days: %Schema{type: :integer, nullable: true},
      min_days: %Schema{type: :integer},
      max_days: %Schema{type: :integer},
      custom: %Schema{type: :boolean, description: "the environment overrides the default"},
      stores: %Schema{type: :string, description: "where the data kind lives"},
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          data_kind: "crash_occurrences",
          days: 90,
          default_days: 90,
          min_days: 7,
          max_days: 3650,
          custom: false,
          stores: "ClickHouse crash occurrences",
          updated_at: nil
        },
        overrides
      )
end
