defmodule Ket.Scripts.DeployRequest do
  @moduledoc """
  A deploy waiting for an environment's approval gate (`deploy_requests`, 03 §21.3, §21.4, 01 §4.5). `changes` is a
  list of `%{"script", "slug", "version", "op" => "deploy" | "end", "track", "rollout_bp", "base"}` (`base`: the
  live version of that script and track when the request was written, for the conflict check on approval; `branch`,
  when set, names the branch deployment the change is for: branch routing, 03 §21.7, request branch `ket/branches`);
  `cap_diff` maps a slug to the capabilities its deploy adds (non-empty: the approver also needs `scripts:grant`).
  `message` is the deploy reason (`-o ket.message`), `reason` the decision's (reject, failure, supersede).
  """
  use Ket.ID.Schema, prefix: "dpr"

  @type t :: %__MODULE__{}

  schema "deploy_requests" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :repo_id, Ket.ID.Type, prefix: "repo"
    field :branch, :string
    field :commit_sha, :binary
    field :changes, Ket.Types.JSON, default: []
    field :cap_diff, Ket.Types.JSON, default: %{}
    field :source, Ecto.Enum, values: [:push, :dashboard, :api, :remote, :flag]
    field :status, Ecto.Enum, values: [:pending, :applied, :rejected, :superseded, :failed]
    field :reason, :string
    field :message, :string
    field :created_by, :string
    field :decided_by, :string
    timestamps()
  end
end
