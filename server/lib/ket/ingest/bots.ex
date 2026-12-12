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

  `presets/0` are the named, versioned user-agent lists the short link click filters add by reference
  (`Ket.Growth.ClickFilters`, 05 §14.2): case-insensitive substrings, plus `empty_ua` (no or an empty User-Agent)
  and `known_bots` (the device-detector bot list `classify/2` uses). The headless names are shared with
  `classify/2`. A preset's `version` goes up whenever its entries change.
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

  @presets [
    %{
      id: "known_bots",
      name: "Known bots",
      version: 1,
      known_bots: true,
      ua: []
    },
    %{
      id: "search_engines",
      name: "Search engines",
      version: 1,
      ua:
        ~w(Googlebot Google-InspectionTool GoogleOther Storebot-Google AdsBot-Google Mediapartners-Google APIs-Google bingbot BingPreview msnbot adidxbot DuckDuckBot DuckDuckGo-Favicons-Bot YandexBot YandexMobileBot YandexImages Baiduspider Applebot Sogou Exabot SeznamBot Yeti/ Qwantbot Qwantify MojeekBot PetalBot coccocbot Daum/) ++
          ["Yahoo! Slurp"]
    },
    %{
      id: "ai_crawlers",
      name: "AI crawlers",
      version: 1,
      ua:
        ~w(GPTBot ChatGPT-User OAI-SearchBot ClaudeBot Claude-User Claude-SearchBot Claude-Web anthropic-ai PerplexityBot Perplexity-User Google-Extended Google-CloudVertexBot CCBot Bytespider Amazonbot meta-externalagent meta-externalfetcher FacebookBot cohere-ai cohere-training-data-crawler Applebot-Extended Diffbot YouBot MistralAI-User DuckAssistBot AI2Bot img2dataset omgili Timpibot PanguBot ImagesiftBot)
    },
    %{
      id: "social_previews",
      name: "Social media embeds",
      version: 1,
      ua:
        ~w(facebookexternalhit Facebot Twitterbot LinkedInBot Slackbot Slack-ImgProxy Discordbot TelegramBot WhatsApp/ Pinterestbot redditbot Embedly SkypeUriPreview MicrosoftPreview Iframely vkShare Mastodon/ XING-contenttabreceiver Mattermost-Bot) ++
          ["Bluesky Cardyb", "Snap URL Preview", "Quora Link Preview"]
    },
    %{
      id: "non_browser",
      name: "Non-browser UAs",
      version: 1,
      empty_ua: true,
      ua:
        ~w(curl/ Wget python-requests python-urllib aiohttp python-httpx Go-http-client okhttp Java/ Apache-HttpClient axios node-fetch undici libwww-perl PostmanRuntime insomnia HTTPie Faraday GuzzleHttp Dart/ Deno/ Bun/ Scrapy reqwest hackney) ++
          @headless
    },
    %{
      id: "monitoring",
      name: "Uptime and monitoring",
      version: 1,
      ua:
        ~w(UptimeRobot Pingdom StatusCake Site24x7 BetterStack Uptime-Kuma Checkly DatadogSynthetics NewRelicPinger Catchpoint GTmetrix Freshping HetrixTools updown.io Cronitor Hyperping check_http Zabbix Pulsetic Chrome-Lighthouse) ++
          ["Better Uptime Bot", "Datadog Agent", "Blackbox Exporter"]
    },
    %{
      id: "security_scanners",
      name: "Security scanners",
      version: 1,
      ua:
        ~w(zgrab masscan Nuclei sqlmap Nikto WPScan Acunetix Netsparker Qualys Nessus OpenVAS CensysInspect Expanse InternetMeasurement Detectify l9explore ZmEu projectdiscovery BitSightBot) ++
          ["Nmap Scripting Engine"]
    }
  ]

  @type class :: String.t()

  @doc ~s(nil for a human, else `"known_bot"`, `"automation"` or `"datacenter"`. Never raises.)
  @spec classify(String.t() | nil, :inet.ip_address() | nil) :: nil | class()
  def classify(ua, ip) do
    cond do
      known_bot?(ua) -> "known_bot"
      is_binary(ua) and :binary.match(ua, @headless) != :nomatch -> "automation"
      datacenter_asn?(Geo.asn(ip)) -> "datacenter"
      true -> nil
    end
  end

  @doc """
  The user-agent presets: `%{id, name, version, ua: [substring], empty_ua: boolean, known_bots: boolean}`.
  """
  @spec presets() :: [map()]
  def presets, do: Enum.map(@presets, &Map.merge(%{empty_ua: false, known_bots: false}, &1))

  @doc "True when `ua` is on the device-detector bot list (the `known_bot` class)."
  @spec known_bot?(String.t() | nil) :: boolean()
  def known_bot?(ua), do: is_binary(ua) and ua != "" and UA.parse(ua).device_type == "bot"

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
