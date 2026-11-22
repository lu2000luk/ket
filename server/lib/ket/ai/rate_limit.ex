defmodule Ket.AI.RateLimit do
  @moduledoc """
  An AI rate limit (`ai_rate_limits`, `rtl_`, 04 §10.3): `rpm` (requests), `tpm` (tokens: the input estimate at
  admission, corrected to the real usage after) over a rolling minute, and `concurrency` (requests in flight), on
  one scope: `env` (`scope_id` NULL), `key` (a `key_` id; NULL = each key on its own) or `user` (an app user id or
  `usr_` id; NULL = each user on its own). Each node enforces `limit ÷ ai node count` (01 §7.4); `global` uses
  Valkey (`KET_VALKEY_URL`) for rpm/tpm instead when it is configured.
  """
  use Ket.ID.Schema, prefix: "rtl"

  @type t :: %__MODULE__{}

  schema "ai_rate_limits" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :scope, Ecto.Enum, values: [:env, :key, :user]
    field :scope_id, :string
    field :rpm, :integer
    field :tpm, :integer
    field :concurrency, :integer
    field :global, :boolean, default: false
    field :enabled, :boolean, default: true
    timestamps()
  end

  @doc false
  def changeset(r, attrs) do
    r
    |> cast(attrs, [:name, :scope, :scope_id, :rpm, :tpm, :concurrency, :global, :enabled])
    |> validate_required([:name, :scope])
    |> validate_length(:name, min: 1, max: 120)
    |> validate_number(:rpm, greater_than: 0, less_than: 100_000_000)
    |> validate_number(:tpm, greater_than: 0, less_than: 1_000_000_000_000)
    |> validate_number(:concurrency, greater_than: 0, less_than: 1_000_000)
    |> validate_some()
    |> validate_scope_id()
  end

  defp validate_some(cs) do
    if Enum.all?([:rpm, :tpm, :concurrency], &is_nil(get_field(cs, &1))),
      do: add_error(cs, :rpm, "set rpm, tpm, concurrency or several"),
      else: cs
  end

  defp validate_scope_id(cs) do
    case {get_field(cs, :scope), get_field(cs, :scope_id)} do
      {_, nil} ->
        cs

      {:env, _} ->
        add_error(cs, :scope_id, "must be empty for scope env")

      {:key, id} ->
        if match?({:ok, _}, Ket.ID.decode(id, "key")),
          do: cs,
          else: add_error(cs, :scope_id, "must be a key_ id")

      {:user, id} ->
        if byte_size(id) in 1..200 and String.valid?(id),
          do: cs,
          else: add_error(cs, :scope_id, "must be text of 1 to 200 bytes")
    end
  end
end
