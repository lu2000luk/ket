defmodule Ket.Ingest.Bots do
  @moduledoc """
  Bot classification for enrichment (02 §3.5). `classify/2` returns nil (human) or the signal class, strongest
  first; `code/1` maps it to the `events.is_bot` value:

    * `"known_bot"` (1): the UA is in the device-detector bot list (`Ket.Ingest.UA` parses it to device type `bot`).
    * `"automation"` (2): the UA names a headless browser. The SDK context flags (`$webdriver`, `$headless`) map to
      the same class in enrichment.
    * `"datacenter"` (3): the IP's ASN (`Ket.Ingest.Geo.asn/1`) belongs to a cloud or hosting provider.

  Behavioral signals (4) come later (02 §3.5 item 4).
  """

  alias Ket.Ingest.{Geo, UA}

  # shortcut: a curated list of large cloud/hosting ASNs, not a full datacenter ASN dataset; extend as needed
  @datacenter_asns MapSet.new([
                     # Amazon (AWS)
                     16_509,
                     14_618,
                     # Microsoft Azure
                     8075,
                     # Google Cloud
                     396_982,
                     # Oracle Cloud
                     31_898,
                     # Alibaba Cloud
                     45_102,
                     # Tencent Cloud
                     132_203,
                     # DigitalOcean
                     14_061,
                     # OVHcloud
                     16_276,
                     # Hetzner Online
                     24_940,
                     # Akamai Connected Cloud (Linode)
                     63_949,
                     # Vultr (Choopa)
                     20_473,
                     # Scaleway
                     12_876,
                     # Contabo
                     51_167,
                     # M247
                     9009,
                     # ColoCrossing
                     36_352
                   ])

  @headless ["HeadlessChrome", "PhantomJS"]

  @type class :: String.t()

  @doc ~s(nil for a human, else `"known_bot"`, `"automation"` or `"datacenter"`. Never raises.)
  @spec classify(String.t() | nil, :inet.ip_address() | nil) :: nil | class()
  def classify(ua, ip) do
    cond do
      is_binary(ua) and UA.parse(ua).device_type == "bot" -> "known_bot"
      is_binary(ua) and :binary.match(ua, @headless) != :nomatch -> "automation"
      datacenter_asn?(Geo.asn(ip)) -> "datacenter"
      true -> nil
    end
  end

  @doc "True for an ASN on the datacenter list."
  def datacenter_asn?(asn), do: MapSet.member?(@datacenter_asns, asn)

  @doc "The `events.is_bot` value of a class (0 for nil)."
  @spec code(nil | class()) :: 0..4
  def code(nil), do: 0
  def code("known_bot"), do: 1
  def code("automation"), do: 2
  def code("datacenter"), do: 3
  def code("behavioral"), do: 4
end
