defmodule Ket.AI.RequestPreset do
  @moduledoc """
  A request preset (`ai_presets`, `pst_`, 04 §25.1): a project-level named request template. Its content lives in
  immutable versions (`Ket.AI.RequestPresetVersion`); `latest_version` is the newest. Environments pin versions with
  labels (`Ket.AI.RequestPresetLabel`).
  """
  use Ket.ID.Schema, prefix: "pst"

  @type t :: %__MODULE__{}

  schema "ai_presets" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :name, :string
    field :description, :string
    field :latest_version, :integer, default: 1
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.RequestPresetVersion do
  @moduledoc """
  One immutable version of a request preset (`ai_preset_versions`): `template` holds the string-keyed fields
  `model`, `provider`, `params`, `system`, `plugins`, `transforms`, `guardrails`, `log_level`.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_preset_versions" do
    field :preset_id, Ket.ID.Type, prefix: "pst", primary_key: true
    field :version, :integer, primary_key: true
    field :template, Ket.Types.JSON, default: %{}
    field :note, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.AI.RequestPresetLabel do
  @moduledoc "An env label of a request preset (`ai_preset_labels`): `label` points at `version` in `env_id`."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_preset_labels" do
    field :preset_id, Ket.ID.Type, prefix: "pst", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :label, :string, primary_key: true
    field :version, :integer
    field :updated_at, :utc_datetime_usec
  end
end
