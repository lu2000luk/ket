defmodule Ket.Messaging.InAppMessage do
  @moduledoc """
  An in-app message (`in_app_messages`, `iam_`, env level, 05 §2.3, §11.6): `kind`, `status` (draft, live, paused,
  archived), the §11.6 `spec`, an optional `starts_at`/`ends_at` window and a `version` bumped by each change.
  `compiled` is the KIR of the spec's `audience` and trigger `where` (`Ket.Messaging.InApp`), written at save.
  """
  use Ket.ID.Schema, prefix: "iam"

  @type t :: %__MODULE__{}

  @kinds ~w(banner modal slide_in tooltip fullscreen survey custom)
  @statuses ~w(draft live paused archived)

  schema "in_app_messages" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :kind, :string
    field :status, :string, default: "draft"
    field :spec, Ket.Types.JSON, default: %{}
    field :compiled, Ket.Types.JSON, default: %{}
    field :starts_at, :utc_datetime_usec
    field :ends_at, :utc_datetime_usec
    field :version, :integer, default: 1
    timestamps()
  end

  @doc "The message kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses
end
