defmodule KetWeb.AIGolden do
  @moduledoc """
  Golden AI fixtures record provider-shaped answers; an `sk` caller always gets OpenRouter's accounting fields
  spliced into the usage object (04 §25.4). `strip/1` drops them from both sides of a fixture comparison.
  """

  @fields ~w(cost is_byok cost_details cache_discount ket_insured)

  def strip(%{} = body) do
    Enum.reduce(["usage", "usageMetadata"], body, fn k, b ->
      case b do
        %{^k => %{} = u} -> Map.put(b, k, Map.drop(u, @fields))
        _ -> b
      end
    end)
  end

  def strip(other), do: other
end
