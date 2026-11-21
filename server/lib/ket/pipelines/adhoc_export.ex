defmodule Ket.Pipelines.AdhocExport do
  @moduledoc """
  One ad-hoc export (`adhoc_exports`, 02 §12.2): a SQL editor query or an insight, written once as a file in
  `Ket.Storage` (kind `exports`) and downloaded through a presigned link. `source` is
  `%{"kind" => "sql", "query", "dialect", "params", "variables"}` or `%{"kind" => "insight", "query" => <insight
  query>}`; `format` `csv` | `jsonl` | `parquet` (SQL) or `csv` | `json` (insight).
  """
  use Ket.ID.Schema, prefix: "exr"

  @type t :: %__MODULE__{}

  schema "adhoc_exports" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"

    field :status, Ecto.Enum,
      values: [:pending, :running, :succeeded, :failed, :cancelled],
      default: :pending

    field :source, Ket.Types.JSON
    field :format, Ecto.Enum, values: [:csv, :jsonl, :parquet, :json]
    field :filename, :string
    field :rows, :integer
    field :bytes, :integer
    field :storage_key, :string
    field :error, :string
    field :created_by, :string
    field :expires_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end
end
