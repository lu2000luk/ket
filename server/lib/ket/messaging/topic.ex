defmodule Ket.Messaging.Topic do
  @moduledoc """
  A subscription topic (`subscription_topics`, `sub_`, project level, 05 §2.3, §12.3): what a user opts in to or
  out of per channel. `default_status` applies without a `user_subscriptions` row; an `opted_in` default turns
  `opted_out` for users in an opt-in consent region (or everywhere with the env setting `opt_in_everywhere`).
  """
  use Ket.ID.Schema, prefix: "sub"

  alias Ket.Messaging.Providers

  @type t :: %__MODULE__{}

  @key ~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/

  schema "subscription_topics" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :channels, Ket.Types.JSON, default: []
    field :default_status, :string, default: "opted_in"
    timestamps()
  end

  @doc "Casts and validates `attrs`."
  def changeset(topic, attrs) do
    topic
    |> cast(attrs, [:key, :name, :channels, :default_status])
    |> validate_required([:key, :name, :channels, :default_status])
    |> validate_format(:key, @key, message: "lowercase letters, digits, _ . - (≤ 64)")
    |> validate_length(:name, min: 1, max: 200)
    |> validate_inclusion(:default_status, ~w(opted_in opted_out))
    |> validate_change(:channels, fn :channels, chs ->
      if is_list(chs) and chs != [] and
           Enum.all?(chs, &(&1 in Providers.channels())),
         do: [],
         else: [channels: "a non-empty list of email, webhook, slack, discord, in_app"]
    end)
    |> unique_constraint(:key, name: :subscription_topics_project_id_key_index)
  end
end
