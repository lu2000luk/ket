defmodule Ket.Ingest.Bots do
  @moduledoc "Stand-in for bot classification (02 §3.5), replaced by the lookups branch: results from `config :ket, :stub_bots` (ua or ip => reason)."

  @spec classify(String.t() | nil, :inet.ip_address() | nil) :: nil | String.t()
  def classify(ua, ip) do
    bots = Application.get_env(:ket, :stub_bots, %{})
    Map.get(bots, ua) || Map.get(bots, ip)
  end
end
