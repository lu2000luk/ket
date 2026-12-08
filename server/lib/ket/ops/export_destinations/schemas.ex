defmodule Ket.Ops.ExportDestinations.Destination do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Pipelines.Destination, as: Dest
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :env_id,
    :kind,
    :url,
    :region,
    :tables,
    :interval,
    :format,
    :compression,
    :columns,
    :filters,
    :path_template,
    :description,
    :enabled,
    :next_window_at
  ]

  @filter %Schema{
    type: :object,
    properties: %{
      column: %Schema{type: :string, maxLength: 63},
      op: %Schema{type: :string, enum: Dest.filter_ops()},
      value: %Schema{
        description: "a string, number or boolean; a list of them (at most 1000) for in / not_in"
      }
    },
    required: [:column, :op, :value],
    additionalProperties: false
  }

  OpenApiSpex.schema(%{
    title: "ExportDestination",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`whk_` id"},
      env_id: %Schema{type: :string},
      kind: %Schema{
        type: :string,
        enum: Enum.map(Dest.kinds(), &to_string/1)
      },
      url: %Schema{type: :string},
      region: %Schema{type: :string, nullable: true},
      tables: %Schema{type: :array, items: %Schema{type: :string}},
      interval: %Schema{type: :string, enum: ["hour", "day"]},
      format: %Schema{type: :string, enum: ["parquet", "csv", "jsonl"]},
      compression: %Schema{type: :string, enum: ["none", "gzip", "zstd"]},
      columns: %Schema{type: :object, nullable: true, additionalProperties: true},
      filters: %Schema{type: :object, nullable: true, additionalProperties: true},
      path_template: %Schema{type: :string, nullable: true},
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean, description: "false while paused"},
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
      kind: %Schema{
        type: :string,
        enum: Enum.map(Dest.kinds(), &to_string/1),
        description:
          "s3 (also R2, MinIO), gcs (HMAC keys), azure, http (POST to a URL), file (tests)"
      },
      url: %Schema{
        type: :string,
        maxLength: 1024,
        description:
          "s3: bucket URL with an optional key prefix, e.g. https://bucket.s3.eu-west-1.amazonaws.com/ket; gcs: https://storage.googleapis.com/<bucket>[/prefix]; azure: https://<account>.blob.core.windows.net/<container>[/prefix]; http: the receiving URL"
      },
      access_key_id: %Schema{
        type: :string,
        maxLength: 512,
        description: "s3/gcs key id, azure account name, http Basic user"
      },
      secret_access_key: %Schema{
        type: :string,
        maxLength: 512,
        description: "s3/gcs secret, azure account key, http Basic password"
      },
      region: %Schema{
        type: :string,
        maxLength: 32,
        description: "s3 region (default from the host)"
      },
      tables: %Schema{
        type: :array,
        minItems: 1,
        items: %Schema{type: :string, enum: Ket.Pipelines.tables()}
      },
      interval: %Schema{type: :string, enum: ["hour", "day"]},
      format: %Schema{type: :string, enum: ["parquet", "csv", "jsonl"]},
      compression: %Schema{
        type: :string,
        enum: ["none", "gzip", "zstd"],
        description: "Parquet's codec, or the csv / jsonl file's (.gz, .zst); default zstd"
      },
      columns: %Schema{
        type: :object,
        description: "per table, the columns to export (default all)",
        additionalProperties: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 200,
          items: %Schema{type: :string, maxLength: 63}
        }
      },
      filters: %Schema{
        type: :object,
        description: "per table, row filters (all must match)",
        additionalProperties: %Schema{type: :array, maxItems: 20, items: @filter}
      },
      path_template: %Schema{
        type: :string,
        maxLength: 512,
        description:
          "file directory under the prefix; placeholders {table} {date} {year} {month} {day} {hour} {env_id} {interval}; default {table}/dt={date}/hour={hour}"
      },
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

  @doc false
  # an example destination (Op examples)
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "s3",
          url: "https://acme-analytics.s3.eu-west-1.amazonaws.com/ket",
          region: nil,
          tables: ["events", "users"],
          interval: "hour",
          format: "parquet",
          compression: "zstd",
          columns: nil,
          filters: nil,
          path_template: nil,
          description: nil,
          enabled: true,
          next_window_at: "2026-03-01T11:00:00.000000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  # input `id` of a destination
  def id_input,
    do: Map.put(env_property(), :id, %Schema{type: :string, description: "`whk_` id"})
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

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "exr_01h455vb4pex5vsknk084sn02q",
          destination_id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          window_start: "2026-03-01T09:00:00.000000Z",
          window_end: "2026-03-01T10:00:00.000000Z",
          status: "pending",
          backfill: false,
          attempts: 0,
          tables: nil,
          error: nil,
          finished_at: nil,
          created_at: "2026-03-01T10:10:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Exports.Adhoc do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :env_id,
    :status,
    :format,
    :filename,
    :rows,
    :bytes,
    :error,
    :created_by,
    :expires_at,
    :finished_at
  ]

  OpenApiSpex.schema(%{
    title: "AdhocExport",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`exr_` id"},
      env_id: %Schema{type: :string},
      status: %Schema{
        type: :string,
        enum: ["pending", "running", "succeeded", "failed", "cancelled"]
      },
      source_kind: %Schema{
        type: :string,
        enum: [
          "sql",
          "insight",
          "insight_file",
          "dashboard_file",
          "report_file",
          "broadcast_file"
        ]
      },
      format: %Schema{
        type: :string,
        enum: ["csv", "jsonl", "parquet", "json", "xlsx", "svg", "png", "pdf", "zip"]
      },
      filename: %Schema{type: :string},
      rows: %Schema{type: :integer, nullable: true},
      bytes: %Schema{type: :integer, nullable: true},
      error: %Schema{type: :string, nullable: true},
      created_by: %Schema{type: :string, nullable: true},
      expires_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "the file is deleted after this"
      },
      expired: %Schema{type: :boolean},
      finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(x),
    do:
      x
      |> Map.take(@fields)
      |> Map.merge(%{
        source_kind: x.source["kind"],
        expired: x.status == :succeeded and is_nil(x.storage_key),
        created_at: x.inserted_at
      })

  @doc false
  # 15 §6.6: an `insights.export` file (`insight_file`, `dashboard_file`, `report_file`) is its creator's with
  # insights:read
  def own_file?(%Ket.Actor{id: me} = actor, %{id: id}, target) when is_binary(me) do
    case Ket.Pipelines.get_adhoc(target, id) do
      {:ok, %{source: %{"kind" => k}, created_by: ^me}}
      when k in ["insight_file", "dashboard_file", "report_file"] ->
        Ket.Authz.can?(actor, "insights:read", target)

      # broadcasts.export_stats files (22 §8)
      {:ok, %{source: %{"kind" => "broadcast_file"}, created_by: ^me}} ->
        Ket.Authz.can?(actor, "messaging:read", target)

      _ ->
        false
    end
  end

  def own_file?(_actor, _input, _target), do: false

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "exr_01h455vb4pex5vsknk084sn02r",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          status: "succeeded",
          source_kind: "sql",
          format: "csv",
          filename: "signups.csv",
          rows: 1200,
          bytes: 48_000,
          error: nil,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          expires_at: "2026-03-08T10:00:05.000Z",
          expired: false,
          finished_at: "2026-03-01T10:00:05.000Z",
          created_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def id_input,
    do:
      Map.merge(Destination.env_property(), %{
        id: %Schema{type: :string, description: "`exr_` id of an ad-hoc export"}
      })
end
