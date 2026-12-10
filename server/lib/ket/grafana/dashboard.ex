defmodule Ket.Grafana.Dashboard do
  @moduledoc """
  A Grafana dashboard Ket generates for an environment and keeps in sync on a `grafana` install
  (`grafana_dashboards`, `gfd_`, 26 §17.3). `state`: `pending` (not pushed yet), `synced`, `drifted` (someone
  edited it in Grafana and the `copy` policy moved Ket's version to `uid`), `detached` (no more pushes) or `error`
  (`last_error`). `policy` decides what a drift does: `overwrite`, `keep_theirs` or `copy`.
  """
  use Ket.ID.Schema, prefix: "gfd"

  @type t :: %__MODULE__{}

  @states ~w(pending synced drifted detached error)
  @policies ~w(overwrite keep_theirs copy)

  schema "grafana_dashboards" do
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :title, :string
    field :uid, :string
    field :folder_uid, :string
    field :url, :string
    field :last_pushed_hash, :string
    field :last_pushed_version, :integer
    field :last_pushed_at, :utc_datetime_usec
    field :grafana_version, :integer
    field :checked_at, :utc_datetime_usec
    field :state, :string, default: "pending"
    field :policy, :string, default: "overwrite"
    field :drift, Ket.Types.JSON
    field :last_error, :string
    field :created_by, :string
    timestamps()
  end

  @doc "The states."
  def states, do: @states

  @doc "The drift policies."
  def policies, do: @policies
end
