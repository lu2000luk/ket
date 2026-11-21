defmodule Ket.Ingest.Geo do
  @moduledoc "Stand-in for the GeoIP lookup (02 §3.4), replaced by the lookups branch: results from `config :ket, :stub_geo` (ip => result)."
  @empty %{country_code: nil, region: nil, city: nil}

  @spec lookup(:inet.ip_address()) :: %{
          country_code: String.t() | nil,
          region: String.t() | nil,
          city: String.t() | nil
        }
  def lookup(ip), do: Map.get(Application.get_env(:ket, :stub_geo, %{}), ip, @empty)
end
