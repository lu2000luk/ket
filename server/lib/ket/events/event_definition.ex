defmodule Ket.Events.EventDefinition do
  @moduledoc "An event name of a project (`event_definitions`, 02 §13)."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "event_definitions" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :name, :string, primary_key: true
    field :description, :string
    field :tags, Ket.Types.JSON, default: []
    field :verified, :boolean, default: false
    field :hidden, :boolean, default: false
    field :icon, Ket.Types.Icon
    field :first_seen, :utc_datetime_usec
    field :last_seen, :utc_datetime_usec
    field :volume_30d, :integer, default: 0
    timestamps()
  end

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [:description, :tags, :verified, :hidden, :icon])
    |> validate_length(:description, max: 2000)
    |> Ket.Events.validate_tags()
  end
end

defmodule Ket.Events.PropertyDefinition do
  @moduledoc """
  A property key of a project (`property_definitions`, 02 §13): `type` as discovered (`string`, `number`,
  `boolean`, `datetime`, `array`, `object` or `mixed`), `pii` `hash | drop | nil` (enforced at the edge, 02 §3.8).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "property_definitions" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :key, :string, primary_key: true
    field :type, :string
    field :pii, :string
    field :description, :string
    field :tags, Ket.Types.JSON, default: []
    field :hidden, :boolean, default: false
    field :first_seen, :utc_datetime_usec
    field :last_seen, :utc_datetime_usec
    timestamps()
  end

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [:description, :tags, :hidden, :pii])
    |> validate_length(:description, max: 2000)
    |> validate_inclusion(:pii, ["hash", "drop"])
    |> Ket.Events.validate_tags()
  end
end
