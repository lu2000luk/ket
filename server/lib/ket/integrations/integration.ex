defmodule Ket.Integrations.Integration do
  @moduledoc """
  An integration install (`integrations`, `int_`, 12 §2.2): `project_id` nil = org level (usable by every project of
  the org), `env_id` set = an env-only install, else a project install (per-env differences in
  `Ket.Integrations.EnvOverride`). `name` is unique per scope; scripts and rules refer to it. `credentials_enc` is a
  `Ket.Vault` envelope of the credential map (never returned); `whk_id` the inbound endpoint when the kind receives.
  """
  use Ket.ID.Schema, prefix: "int"

  @type t :: %__MODULE__{}

  @statuses [:unknown, :ok, :degraded, :failing, :disabled]

  @derive {Inspect, except: [:credentials_enc]}
  schema "integrations" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, :string
    field :name, :string
    field :provides, Ket.Types.JSON, default: []
    field :config, Ket.Types.JSON, default: %{}
    field :credentials_enc, :binary, redact: true
    field :kid, :string
    field :whk_id, Ket.ID.Type, prefix: "whk"
    field :cnn_id, Ket.ID.Type, prefix: "cnn"
    field :status, Ecto.Enum, values: @statuses, default: :unknown
    field :failures, :integer, default: 0
    field :last_check_at, :utc_datetime_usec
    field :last_error, :string

    # a forwarder dropped data for this install: `degraded` until then, whatever the health check says (21 §5.2)
    field :degraded_until, :utc_datetime_usec
    field :degraded_reason, :string
    field :cursor, Ket.Types.JSON, default: %{}
    field :enabled, :boolean, default: true
    field :created_by, :string
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "The status values."
  def statuses, do: @statuses

  @name ~r/\A[a-z0-9][a-z0-9_\-]{0,62}\z/

  @doc false
  def changeset(i, attrs) do
    i
    |> cast(attrs, [:kind, :name, :provides, :config, :enabled])
    |> validate_required([:kind, :name])
    |> validate_format(:name, @name,
      message: "must start with a-z or 0-9 and use a-z, 0-9, _ and - (at most 63)"
    )
    |> unique_constraint(:name, name: :integrations_org_id_name_index, message: taken())
    |> unique_constraint(:name, name: :integrations_project_id_name_index, message: taken())
    |> unique_constraint(:name, name: :integrations_env_id_name_index, message: taken())
  end

  defp taken, do: "an integration with this name exists here"

  @doc "Where the install lives: `:org`, `:project` or `:environment`."
  def level(%__MODULE__{project_id: nil}), do: :org
  def level(%__MODULE__{env_id: nil}), do: :project
  def level(%__MODULE__{}), do: :environment
end
