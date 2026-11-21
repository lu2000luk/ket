defmodule Ket.Ingest.UA do
  @moduledoc "Stand-in for the UA parser (02 §3.5), replaced by the lookups branch: results from `config :ket, :stub_ua` (ua => result)."
  @empty %{browser: nil, browser_version: nil, os: nil, os_version: nil, device_type: nil}

  @spec parse(String.t()) :: %{
          browser: String.t() | nil,
          browser_version: String.t() | nil,
          os: String.t() | nil,
          os_version: String.t() | nil,
          device_type: String.t() | nil
        }
  def parse(ua), do: Map.get(Application.get_env(:ket, :stub_ua, %{}), ua, @empty)
end
