defmodule Ket.RepoCase.Fixture do
  @moduledoc false
  # Schema over the test-only migration in test/support/migrations.
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type Ecto.UUID
  @timestamps_opts [type: :utc_datetime_usec]
  schema "repo_fixtures" do
    belongs_to :parent, __MODULE__
    field :ref_id, Ecto.UUID
    field :slug, :string
    field :kind, Ecto.Enum, values: [:a, :b, :c]
    field :active, :boolean, default: false
    field :settings, Ket.Types.JSON, default: %{}
    field :tags, Ket.Types.JSON
    field :cost_micros, :integer
    timestamps()
  end
end
