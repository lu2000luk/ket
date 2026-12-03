defmodule Ket.Pipelines.AdhocExport do
  @moduledoc """
  One ad-hoc export (`adhoc_exports`, 02 §12.2): a SQL editor query or an insight, written once as a file in
  `Ket.Storage` (kind `exports`) and downloaded through a presigned link. `source` is
  `%{"kind" => "sql", "query", "dialect", "params", "variables"}`, `%{"kind" => "insight", "query" => <insight
  query>}` or `%{"kind" => "insight_file", "source", "options", ...}` (an `insights.export` file, 15 §6.5) or `%{"kind" => "dashboard_file", "tiles", ...}` (a `dashboards.export`
  file, 15 §6.1); `format`
  `csv` | `jsonl` | `parquet` (SQL), `csv` | `json` (insight) or `csv` | `json` | `xlsx` | `svg` | `png` | `pdf`
  (insight file), `xlsx` | `svg` | `png` | `pdf` (dashboard file), `xlsx` | `svg` | `zip` (report file: `reports.export`).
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

    field :format, Ecto.Enum,
      values: [:csv, :jsonl, :parquet, :json, :xlsx, :svg, :png, :pdf, :zip]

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
