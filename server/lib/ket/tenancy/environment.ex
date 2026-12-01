defmodule Ket.Tenancy.Environment do
  @moduledoc false
  use Ket.ID.Schema, prefix: "env"
  import Ecto.Query, only: [from: 2, or_where: 3]

  schema "environments" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :name, :string
    field :kind, Ecto.Enum, values: [:production, :staging, :development, :custom]
    field :config_version, :integer, default: 0
    field :retention_days, :integer, default: 365
    field :identity_link_env_id, Ket.ID.Type, prefix: "env"
    field :identity_secrets, Ket.Types.JSON, default: [], redact: true
    field :settings, Ket.Types.JSON, default: %{}
    # the behaviour switches set explicitly (Ket.Tenancy.EnvBehaviour); the rest follow the kind
    field :behaviour, Ket.Types.JSON, default: %{}
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  def changeset(env, attrs) do
    env
    |> cast(attrs, [
      :slug,
      :name,
      :kind,
      :retention_days,
      :identity_link_env_id,
      :settings,
      :behaviour
    ])
    |> validate_required([:slug, :name, :kind])
    |> validate_number(:retention_days, greater_than: 0)
    |> Ket.Tenancy.validate_slug()
    |> foreign_key_constraint(:identity_link_env_id)
    |> validate_identity_link()
    |> unique_constraint(:slug, name: :environments_project_id_slug_index)
  end

  def create_changeset(env, attrs) do
    env
    |> cast(attrs, [:project_id])
    |> changeset(attrs)
    |> validate_required([:project_id])
    |> foreign_key_constraint(:project_id)
    |> put_change(:identity_secrets, [new_secret()])
  end

  # 01 4.1: the linked env must be another live env of the same project.
  defp validate_identity_link(cs) do
    link = get_change(cs, :identity_link_env_id)
    project_id = get_field(cs, :project_id)

    cond do
      is_nil(link) ->
        cs

      link == cs.data.id || !live_env_in?(link, project_id) ->
        add_error(
          cs,
          :identity_link_env_id,
          "must be another live environment of the same project"
        )

      # 02 §8.6: no chains, in either direction
      chained?(link, cs.data.id) ->
        add_error(cs, :identity_link_env_id, "links cannot be chained")

      true ->
        cs
    end
  end

  defp chained?(link, id) do
    q = from e in __MODULE__, where: e.id == ^link and not is_nil(e.identity_link_env_id)

    q =
      if id,
        do: or_where(q, [e], e.identity_link_env_id == ^id and is_nil(e.deleted_at)),
        else: q

    Ket.Repo.exists?(q)
  end

  defp live_env_in?(id, project_id) do
    Ket.Repo.exists?(
      from e in __MODULE__,
        where: e.id == ^id and e.project_id == ^project_id and is_nil(e.deleted_at)
    )
  end

  @doc false
  # 01 4.7: HS256 key (its ASCII text is the HMAC key) plus the kid that names it in a token.
  def new_secret do
    %{
      "kid" => Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false),
      "secret" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
      "created_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end
end
