defmodule Ket.GitSource.Source do
  @moduledoc """
  A project's git source (`git_sources`, `gsr_`, 14 §7.1): in `mode` `forge` the repository `repository` on forge
  integration `integration_id` is the primary one and Ket's follows it; `ket` keeps the settings while Ket's own
  repository is the primary again. An empty `branch_map` is the default one (`Ket.GitSource.BranchMap`).
  """
  use Ket.ID.Schema, prefix: "gsr"

  @type t :: %__MODULE__{}

  schema "git_sources" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :mode, Ecto.Enum, values: [:ket, :forge], default: :forge
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :repository, :string
    field :clone_url, :string
    field :web_url, :string
    field :default_branch, :string
    field :path_prefix, :string, default: ""
    field :branch_map, Ket.Types.JSON, default: []
    field :write_via, Ecto.Enum, values: [:auto, :push, :api], default: :auto
    field :protected, Ecto.Enum, values: [:pull_request, :refuse], default: :pull_request
    field :branch_prefix, :string, default: "ket/"
    field :poll_seconds, :integer, default: 60
    field :write_timeout_s, :integer, default: 60
    field :max_fetch_mib, :integer, default: 200
    field :fetch_timeout_s, :integer, default: 600
    field :alert_after, :integer, default: 3
    field :write_log_days, :integer, default: 90

    field :deploy_approval, Ecto.Enum,
      values: [:forge_or_ket, :ket, :forge],
      default: :forge_or_ket

    field :match_email, Ecto.Enum, values: [:verified, :any, :off], default: :verified
    field :checks, :boolean, default: true
    field :delete_branches, :boolean, default: true
    field :pr_poll_seconds, :integer, default: 300
    field :test_timeout_s, :integer, default: 120
    field :status, Ecto.Enum, values: [:new, :ok, :error], default: :new
    field :last_error, :string
    field :failures, :integer, default: 0
    field :last_trigger, :string
    field :last_sync_at, :utc_datetime_usec
    field :last_pulls_at, :utc_datetime_usec
    field :pulls_error, :string
    field :checks_error, :string
    field :created_by, :string
    timestamps()
  end
end

defmodule Ket.GitSource.SourceRef do
  @moduledoc """
  What one forge ref (`name`, full) was last followed as (`git_source_refs`): the `local` ref, the forge commit `sha`
  and Ket's `commit` for it (the same without a path prefix), or the `error` of the last try at `sha`.
  """
  use Ecto.Schema

  @primary_key false
  schema "git_source_refs" do
    field :source_id, Ket.ID.Type, prefix: "gsr", primary_key: true
    field :name, :string, primary_key: true
    field :local, :string
    field :sha, :string
    field :commit, :string
    field :error, :string
    field :synced_at, :utc_datetime_usec
  end
end

defmodule Ket.GitSource.Write do
  @moduledoc """
  One write Ket sends to the forge (`git_forge_writes`, `gfw_`, 14 §7.3): forge ref `name`, `local` ref, Ket's
  `commit`, the forge's `forge_sha`. `pending`: on its way or accepted and not recorded here yet, so the follower
  leaves the branch alone for `write_timeout_s` and then takes the commit over as `actor_id`; `queued`: a change that
  is live already and waits for its commit (`changes`: `%{"env", "dirs"}`); then `done`, `pull_request` or `failed`.
  """
  use Ket.ID.Schema, prefix: "gfw"

  @type t :: %__MODULE__{}

  schema "git_forge_writes" do
    field :source_id, Ket.ID.Type, prefix: "gsr"
    field :name, :string
    field :local, :string
    field :commit, :string
    field :forge_sha, :string

    field :status, Ecto.Enum,
      values: [:queued, :pending, :done, :pull_request, :failed],
      default: :pending

    field :actor_id, :string
    field :message, :string
    field :changes, Ket.Types.JSON
    field :error, :string
    timestamps()
  end
end

defmodule Ket.GitSource.Push do
  @moduledoc """
  Who pushed commit `sha` to forge branch `branch` (`git_source_pushes`), as the forge's push webhook says: `pusher`
  `%{"id", "login"}`. The follower acts as the member that account belongs to. Kept for `write_log_days`.
  """
  use Ecto.Schema

  @primary_key false
  schema "git_source_pushes" do
    field :source_id, Ket.ID.Type, prefix: "gsr", primary_key: true
    field :branch, :string, primary_key: true
    field :sha, :string, primary_key: true
    field :pusher, Ket.Types.JSON
    field :at, :utc_datetime_usec
  end
end

defmodule Ket.GitSource.PullRequest do
  @moduledoc """
  A pull or merge request of a project's forge repository (`forge_pull_requests`, `fpr_`, 14 §7.5): the ones a Ket
  write became (`opened_by_ket`, `reason` why the write could not go to `target_branch` itself) and those opened on the
  forge against a mapped branch. `number` is as the forge counts.

  `Ket.GitSource.PullRequests` keeps it current: `author` and `merged_by` (`%{"id", "login"}`, `merged_by` with
  `"member"` when merged from Ket), `commit` and `base_commit` (Ket's commits of the head and of where it left the
  target branch), `authors` (the members whose change it is: they cannot approve it), `author_accounts` (ids of the
  forge accounts that committed or pushed it), `authors_partial` (it has more commits than Ket reads, so no approval
  counts), `deploy_request_id` (the target environment's), `approvals` (`%{"user", "member_id", "state", "sha", "at", "counts", "why"}`), `checks` (what Ket
  last reported to the forge, `Ket.GitSource.Checks`) and `error` (why Ket does not build or deploy it).
  """
  use Ket.ID.Schema, prefix: "fpr"

  @type t :: %__MODULE__{}

  schema "forge_pull_requests" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :repository, :string
    field :number, :integer
    field :url, :string
    field :title, :string
    field :source_branch, :string
    field :target_branch, :string
    field :head_sha, :string
    field :state, Ecto.Enum, values: [:open, :merged, :closed], default: :open
    field :opened_by_ket, :boolean, default: false
    field :created_by, :string
    field :reason, :string
    field :author, Ket.Types.JSON
    field :draft, :boolean, default: false
    field :fork, :boolean, default: false
    field :commit, :string
    field :base_commit, :string
    field :authors, Ket.Types.JSON, default: []
    field :author_accounts, Ket.Types.JSON, default: []
    field :authors_partial, :boolean, default: false
    field :approvals, Ket.Types.JSON, default: []
    field :checks, Ket.Types.JSON, default: %{}
    field :merge_sha, :string
    field :merged_by, Ket.Types.JSON
    field :deploy_request_id, Ket.ID.Type, prefix: "dpr"
    field :error, :string
    field :synced_at, :utc_datetime_usec
    timestamps()
  end
end
