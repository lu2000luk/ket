defmodule Ket.Ops.ExportDestinations.Destination do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [:id, :env_id, :kind, :url, :tables, :interval, :description, :enabled, :next_window_at]

  OpenApiSpex.schema(%{
    title: "ExportDestination",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`whk_` id"},
      env_id: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["s3", "file"]},
      url: %Schema{type: :string},
      tables: %Schema{type: :array, items: %Schema{type: :string}},
      interval: %Schema{type: :string, enum: ["hour", "day"]},
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      next_window_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "start of the next window to be scheduled"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  # never the credentials
  def render(d),
    do:
      d |> Map.take(@fields) |> Map.merge(%{created_at: d.inserted_at, updated_at: d.updated_at})

  @doc false
  def env_property,
    do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  @doc false
  # the fields create and update share; credentials are sensitive inputs
  def fields,
    do: %{
      kind: %Schema{type: :string, enum: ["s3", "file"]},
      url: %Schema{
        type: :string,
        maxLength: 1024,
        description:
          "s3: bucket URL with an optional key prefix, e.g. https://bucket.s3.eu-west-1.amazonaws.com/ket"
      },
      access_key_id: %Schema{type: :string, maxLength: 512},
      secret_access_key: %Schema{type: :string, maxLength: 512},
      tables: %Schema{
        type: :array,
        minItems: 1,
        items: %Schema{type: :string, enum: Ket.Pipelines.tables()}
      },
      interval: %Schema{type: :string, enum: ["hour", "day"]},
      description: %Schema{type: :string, maxLength: 1000},
      enabled: %Schema{type: :boolean}
    }

  @doc false
  # the audit diff of a change, without credentials
  def changes(old, new, keys) do
    for k <- keys, k not in [:access_key_id, :secret_access_key], into: %{} do
      {k, [old && Map.get(old, k), Map.get(new, k)]}
    end
  end
end

defmodule Ket.Ops.ExportDestinations.Run do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :destination_id,
    :env_id,
    :window_start,
    :window_end,
    :status,
    :backfill,
    :attempts,
    :tables,
    :error,
    :finished_at
  ]

  OpenApiSpex.schema(%{
    title: "ExportRun",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`exr_` id, also the file name stem"},
      destination_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      window_start: %Schema{type: :string, format: :"date-time"},
      window_end: %Schema{type: :string, format: :"date-time", description: "exclusive"},
      status: %Schema{
        type: :string,
        enum: ["pending", "running", "succeeded", "failed", "cancelled"]
      },
      backfill: %Schema{type: :boolean},
      attempts: %Schema{type: :integer},
      tables: %Schema{
        type: :object,
        nullable: true,
        description: "per table: rows, files, schema_hash"
      },
      error: %Schema{type: :string, nullable: true},
      finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(r), do: r |> Map.take(@fields) |> Map.put(:created_at, r.inserted_at)
end
