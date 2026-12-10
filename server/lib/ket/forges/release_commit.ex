defmodule Ket.Forges.ReleaseCommit do
  @moduledoc """
  One commit of a forge release (`release_commits`, 14 §5.3): from the compare between the previous release's
  commit and this one, newest first by `position` (0 = the release's own commit), at most 1000 per release
  (`releases.commits_truncated` beyond). `files` are the paths the commit touched (≤ 300). The id is an internal
  UUIDv7.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "release_commits" do
    field :release_id, Ket.ID.Type, prefix: "rel"
    field :position, :integer
    field :sha, :string
    field :parent_sha, :string
    field :author_name, :string
    field :author_email, :string
    field :authored_at, :utc_datetime_usec
    field :message, :string
    field :url, :string
    field :files, Ket.Types.JSON, default: []
  end
end
