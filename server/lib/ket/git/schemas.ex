defmodule Ket.Git.Repository do
  @moduledoc """
  A project's git repository (`git_repos`, 03 §21.3). `settings`: `protected` (branch globs, `*` only: no
  non-fast-forward push and no delete) and `max_branches` (default 100). `forge_url` set means the primary repository
  is on a forge (14 §7.1, `Ket.GitSource`): this one follows it and refuses every other write. Until `frozen_until`
  the repository moves between the two (14 §7.6) and takes no write but the move's.
  """
  use Ket.ID.Schema, prefix: "repo"

  @type t :: %__MODULE__{}

  schema "git_repos" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :default_branch, :string, default: "main"
    field :settings, Ket.Types.JSON, default: %{}
    field :forge_url, :string
    field :frozen_until, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.Git.StoredObject do
  @moduledoc """
  One object of a project (`git_objects`): `data` is the zlib stream of the body when it is at most 64 KiB, else
  `storage_key` names it in `Ket.Storage`. `type` is the pack code (1 commit, 2 tree, 3 blob, 4 tag).
  """
  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "git_objects" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :sha, :binary, primary_key: true
    field :type, :integer
    field :size, :integer
    field :data, :binary
    field :storage_key, :string
    timestamps(updated_at: false)
  end
end

defmodule Ket.Git.Ref do
  @moduledoc "A ref (`git_refs`); `version` is the compare-and-set counter every update bumps (03 §21.4 step 4)."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "git_refs" do
    field :repo_id, Ket.ID.Type, prefix: "repo", primary_key: true
    field :name, :string, primary_key: true
    field :sha, :binary
    field :version, :integer
    field :updated_by, :string
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.Git.RefLog do
  @moduledoc "One ref move (`git_ref_log`): who, how (`via`), from and to which commit."
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "git_ref_log" do
    field :repo_id, Ket.ID.Type, prefix: "repo"
    field :name, :string
    field :old_sha, :binary
    field :new_sha, :binary
    field :actor, :string
    field :via, Ecto.Enum, values: [:push, :dashboard, :api, :remote, :system]
    field :deployment_ids, Ket.Types.JSON, default: []
    field :deploy_request_id, Ket.ID.Type, prefix: "dpr"
    timestamps(updated_at: false)
  end
end
