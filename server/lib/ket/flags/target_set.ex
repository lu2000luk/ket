defmodule Ket.Flags.TargetSet do
  @moduledoc """
  One id of a large individual-target list (`flag_target_sets`, 05 §2.1). A state's `targets` names the list as
  `{"set": set_id, "count": n}`; `Ket.Flags.Store.list_for_payload/1` expands it.
  """
  use Ecto.Schema

  @primary_key false
  schema "flag_target_sets" do
    field :set_id, Ecto.UUID, primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env"
    field :value, :string, primary_key: true
  end
end

defmodule Ket.Flags.TargetUpload do
  @moduledoc """
  A target-set upload (`flag_target_uploads`): who a set belongs to (env, flag, variant), how many ids it holds and
  when it was swapped into the state (`committed_at`; nil while chunks are still staged).
  """
  use Ecto.Schema

  @primary_key {:set_id, Ecto.UUID, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "flag_target_uploads" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :flag_id, Ket.ID.Type, prefix: "flg"
    field :variant, :string
    field :count, :integer, default: 0
    field :committed_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end

defmodule Ket.Flags.CodeRef do
  @moduledoc "Where a flag key appears in a repository (`flag_code_refs`, 05 §2.1, §7.2), uploaded by `ket flags scan`."
  use Ecto.Schema

  @primary_key false
  schema "flag_code_refs" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :repo, :string, primary_key: true
    field :branch, :string, primary_key: true
    field :flag_key, :string, primary_key: true
    field :path, :string, primary_key: true
    field :line, :integer, primary_key: true
    field :commit_sha, :string
    field :inserted_at, :utc_datetime_usec
  end
end
