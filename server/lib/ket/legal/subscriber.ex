defmodule Ket.Legal.Subscriber do
  @moduledoc """
  Someone who asked for sub-processor change notices (`subprocessor_subscribers`, `sps_`, 22 §13.2). `status`:
  `pending` (the address is not confirmed: nothing but the confirmation is sent), `confirmed`, `unsubscribed`. The
  `sent_at` is the last confirmation mail, `asks` how many went out since `asked_at`, the first one. The address is sealed (`Ket.Legal.Sealed`, `%{"email"}`); `email_hash` (`Ket.Legal.Tokens.email_hash/2`) finds it again.
  """
  use Ket.ID.Schema, prefix: "sps"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed, :email]}

  schema "subprocessor_subscribers" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :status, :string, default: "pending"
    field :sealed, :binary, redact: true
    field :kid, :string
    field :email, :string, virtual: true, redact: true
    field :email_hash, :binary, redact: true
    field :locale, :string
    field :sent_at, :utc_datetime_usec
    field :asked_at, :utc_datetime_usec
    field :asks, :integer, default: 0
    field :confirmed_at, :utc_datetime_usec
    field :unsubscribed_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The statuses."
  def statuses, do: ~w(pending confirmed unsubscribed)
end
