defmodule Ket.Feedback.Cluster do
  @moduledoc """
  A row of `feedback_clusters` (06 §3.4): feedback grouped by embedding similarity. `centroid` is the mean embedding
  of its members (`embedding_model` names the model), `size` the member count; `titled_size` is the size when the
  title was generated (a change over 20 % regenerates it unless a member edited it: `title_edited`). A merged
  cluster keeps its row with status `merged` and `merged_into_id`.
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "fcl", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "feedback_clusters" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :title, :string
    field :summary, :string
    field :size, :integer, default: 0
    field :titled_size, :integer, default: 0
    field :title_edited, :boolean, default: false
    field :centroid, Ket.Types.JSON, default: []
    field :embedding_model, :string
    field :issue_id, Ket.ID.Type, prefix: "iss"
    field :status, :string, default: "open"
    field :merged_into_id, Ket.ID.Type, prefix: "fcl"
    field :inserted_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
  end
end
