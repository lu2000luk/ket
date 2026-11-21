defmodule Ket.Ingest.Bots do
  @moduledoc """
  Bot classification for enrichment (02 §3.5). `classify/2` returns nil (human) or the signal class, strongest
  first; `code/1` maps it to the `events.is_bot` value:

    * `"known_bot"` (1): the UA is in the device-detector bot list (`Ket.Ingest.UA` parses it to device type `bot`).
    * `"automation"` (2): the UA names a headless browser. The SDK context flags (`$webdriver`, `$headless`) map to
      the same class in enrichment.
    * `"datacenter"` (3): the IP's ASN (`Ket.Ingest.Geo.asn/1`) belongs to a cloud or hosting provider.

  Behavioral signals (4) come later (02 §3.5 item 4).

  The datacenter list is curated: cloud, VPS and dedicated-hosting networks whose addresses end users do not browse
  from. No maintained, redistributable ASN-to-hosting classification exists under a licence Ket can bundle (the
  DB-IP ASN Lite file maps an IP to its ASN, not to a kind of network), so the list names large providers only and
  leaves out CDNs and consumer VPN/relay networks (Cloudflare WARP, iCloud Private Relay, Google), which carry real
  users. Operators with their own data extend it with `config :ket, :ingest, datacenter_asns: [asn, ...]`.
  """

  alias Ket.Ingest.{Geo, UA}

  @datacenter_asns MapSet.new([
                     # Amazon (AWS)
                     16_509,
                     14_618,
                     8987,
                     # Microsoft Azure
                     8075,
                     # Google Cloud
                     396_982,
                     # Oracle Cloud
                     31_898,
                     # Alibaba Cloud
                     45_102,
                     37_963,
                     # Tencent Cloud
                     132_203,
                     45_090,
                     # Huawei Cloud
                     136_907,
                     # IBM Cloud (SoftLayer)
                     36_351,
                     # Rackspace
                     27_357,
                     33_070,
                     # Leaseweb
                     60_781,
                     16_265,
                     30_633,
                     28_753,
                     # Equinix Metal
                     54_825,
                     # Kamatera
                     36_007,
                     # GoDaddy
                     26_496,
                     # Hostinger
                     47_583,
                     # IONOS
                     8560,
                     # netcup
                     197_540,
                     # Psychz
                     40_676,
                     # QuadraNet
                     8100,
                     # Zenlayer
                     21_859,
                     # Servers.com
                     7979,
                     # Selectel
                     49_505,
                     # Timeweb
                     9123,
                     # Aruba
                     31_034,
                     # UpCloud
                     202_053,
                     # DataCamp (CDN77 hosting)
                     60_068,
                     # DigitalOcean
                     14_061,
                     # OVHcloud
                     16_276,
                     # Hetzner Online
                     24_940,
                     213_230,
                     # Akamai Connected Cloud (Linode)
                     63_949,
                     # Vultr (Choopa)
                     20_473,
                     # Scaleway
                     12_876,
                     # Contabo
                     51_167,
                     40_021,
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

  @doc "True for an ASN on the datacenter list (or the operator's `datacenter_asns`)."
  def datacenter_asn?(nil), do: false

  def datacenter_asn?(asn) do
    MapSet.member?(@datacenter_asns, asn) or
      asn in (Application.get_env(:ket, :ingest, [])[:datacenter_asns] || [])
  end

  @doc "The `events.is_bot` value of a class (0 for nil)."
  @spec code(nil | class()) :: 0..4
  def code(nil), do: 0
  def code("known_bot"), do: 1
  def code("automation"), do: 2
  def code("datacenter"), do: 3
  def code("behavioral"), do: 4
end
