defmodule Ket.Tenancy.Environment do
  @moduledoc false
  use Ket.ID.Schema, prefix: "env"

  # Inspect would otherwise print the secrets into logs.
  @derive {Inspect, except: [:identity_secrets]}
  schema "environments" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :name, :string
    field :kind, Ecto.Enum, values: [:production, :staging, :development, :custom]
    field :config_version, :integer, default: 0
    field :retention_days, :integer, default: 365
    field :identity_link_env_id, Ket.ID.Type, prefix: "env"
    field :identity_secrets, Ket.Types.JSON, default: []
    field :settings, Ket.Types.JSON, default: %{}
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  def changeset(env, attrs) do
    env
    |> cast(attrs, [:slug, :name, :kind, :retention_days, :identity_link_env_id, :settings])
    |> validate_required([:slug, :name, :kind])
    |> validate_number(:retention_days, greater_than: 0)
    |> Ket.Tenancy.validate_slug()
    |> foreign_key_constraint(:identity_link_env_id)
    |> unique_constraint(:slug, name: :environments_project_id_slug_index)
  end

  def create_changeset(env, attrs) do
    env
    |> changeset(attrs)
    |> cast(attrs, [:project_id])
    |> validate_required([:project_id])
    |> foreign_key_constraint(:project_id)
    |> put_change(:identity_secrets, [new_secret()])
  end

  # 01 4.7: HS256 key plus the kid that names it in a token header.
  defp new_secret do
    %{
      "kid" => Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false),
      "secret" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    }
  end
end
