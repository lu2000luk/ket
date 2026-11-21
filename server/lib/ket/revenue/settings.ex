defmodule Ket.Revenue.Settings do
  @moduledoc """
  Per-environment revenue settings (`revenue_settings`): the reporting currency and the FX table.

  `fx_rates` maps an ISO 4217 code to how many units of the reporting currency one unit of it is worth. A currency
  missing there falls back to the built-in table (`Ket.Revenue.Money.default_usd/0`: approximate USD values, cross
  rates through USD). Conversion happens at ingest: a changed table applies to events received afterwards.
  """
  use Ket.ID.Schema, prefix: "cfg"

  @type t :: %__MODULE__{}

  schema "revenue_settings" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :reporting_currency, :string, default: "USD"
    field :fx_rates, Ket.Types.JSON, default: %{}
    timestamps()
  end

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [:reporting_currency, :fx_rates])
    |> update_change(:reporting_currency, &String.upcase/1)
    |> validate_required([:reporting_currency])
    |> validate_format(:reporting_currency, ~r/\A[A-Z]{3}\z/, message: "must be an ISO 4217 code")
    |> validate_change(:fx_rates, fn :fx_rates, r ->
      if is_map(r) and map_size(r) <= 300 and Enum.all?(r, &rate?/1),
        do: [],
        else: [fx_rates: "must map ISO 4217 codes to positive rates (at most 300)"]
    end)
    |> unique_constraint(:env_id)
  end

  defp rate?({c, v}),
    do: is_binary(c) and c =~ ~r/\A[A-Z]{3}\z/ and is_number(v) and v > 0 and v < 1.0e12
end
