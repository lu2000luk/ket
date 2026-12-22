defmodule Ket.Cloudflare.Destination do
  @moduledoc """
  One Cloudflare OTLP destination Ket serves (`cloudflare_destinations`, `cfd_`, 28 §6, §20): `signal` (Cloudflare
  destinations carry one), `name` (the destination's name at Cloudflare, unique in the env), `key_id` (the `sk` key
  bound to this row), `mode` (`paste`: the admin entered the values; `api`: Ket made it, #581; `tail`: the Tail
  Worker template), `integration_id` and `cloudflare_ref` (API mode). `items_per_min` nil is the instance default.
  `verified_at` is the first request that arrived; the counters are totals, written every
  `KET_CLOUDFLARE_FLUSH_S` (`Ket.Cloudflare.State`).
  """
  use Ket.ID.Schema, prefix: "cfd"

  @type t :: %__MODULE__{}

  schema "cloudflare_destinations" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :name, :string
    field :signal, Ecto.Enum, values: [:traces, :logs]
    field :mode, Ecto.Enum, values: [:paste, :api, :tail], default: :paste
    field :key_id, Ket.ID.Type, prefix: "key"
    field :cloudflare_ref, :string
    field :sample_ratio, :float, default: 1.0
    field :items_per_min, :integer
    field :service_map, Ket.Types.JSON, default: %{}
    field :verified_at, :utc_datetime_usec
    field :last_delivery_at, :utc_datetime_usec
    field :last_error, :string
    field :last_error_at, :utc_datetime_usec
    field :requests, :integer, default: 0
    field :items, :integer, default: 0
    field :bytes, :integer, default: 0
    field :rejected, :integer, default: 0
    field :deduped, :integer, default: 0
    field :sampled, :integer, default: 0
    field :limited, :integer, default: 0
    field :created_by, Ket.ID.Type, prefix: "mem"
    # the install's Cloudflare account when it uses one (`Destinations.fetch/1`)
    field :account_id, :string, virtual: true
    timestamps()
  end

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [:name, :sample_ratio, :items_per_min, :service_map])
    |> validate_required([:name, :sample_ratio, :service_map])
    # Cloudflare's own rule for destination names
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9-]*[a-z0-9]\z/,
      message: "must use a-z, 0-9 and -, and start and end with a letter or digit"
    )
    |> validate_length(:name, max: 64)
    |> validate_number(:sample_ratio, greater_than_or_equal_to: 0, less_than_or_equal_to: 1)
    |> validate_number(:items_per_min, greater_than: 0, less_than_or_equal_to: 100_000_000)
    |> validate_change(:service_map, &services/2)
    |> unique_constraint(:name,
      name: :cloudflare_destinations_env_id_name_index,
      message: "a destination with this name exists in this environment"
    )
  end

  defp services(:service_map, map) do
    max = Ket.Cloudflare.setting(:cloudflare_max_services)

    ok? =
      is_map(map) and map_size(map) <= max and
        Enum.all?(map, fn {k, v} -> name?(k) and name?(v) end)

    if ok?,
      do: [],
      else: [
        service_map:
          "must map at most #{max} worker names (KET_CLOUDFLARE_MAX_SERVICES) to service names of 1 to 256 characters"
      ]
  end

  defp name?(v), do: is_binary(v) and String.trim(v) != "" and String.length(v) <= 256
end
