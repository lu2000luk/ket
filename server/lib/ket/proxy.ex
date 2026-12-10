defmodule Ket.Proxy do
  @moduledoc """
  Reverse proxy and CDN trust (12 §3, R-30): which socket peers are trusted proxies, the client address and scheme
  they forward, and the CDN geo headers, for every path of the public listener (`KetWeb.Plugs.ClientIP`). The admin
  listener never calls it.

  Trust: the peer is trusted when it is in the effective list = `KET_TRUSTED_PROXIES` CIDRs ∪ preset ranges
  (`Ket.Proxy.Presets`, `Ket.Proxy.Ranges`) ∪ the deprecated `KET_INGEST_TRUSTED_PROXIES`. An untrusted peer is the
  client and every forwarding header is ignored.

  Client IP (§3.3): the first header of `KET_CLIENT_IP_HEADERS` (default `auto`: the active presets' dedicated
  headers, then `forwarded`, then `x-forwarded-for`) that yields an address wins. A dedicated header counts only
  when the peer is in the ranges of a preset that owns it, or no preset owning it is active (an operator who lists
  `cf-connecting-ip` for a Cloudflare Tunnel's local peer). `Forwarded` and `X-Forwarded-For` are walked right to
  left past trusted hops (`Ket.Proxy.Parse.walk/2`).

  Geo (§3.4): `KET_GEO_HEADERS` (`auto`: the mapping of the preset whose ranges hold the peer, else the `custom`
  mapping when one is set; `off`; a preset mapping, honoured under the same ownership rule; `custom`:
  `KET_GEO_CUSTOM_HEADERS`, with `KET_INGEST_REGION_HEADER` / `KET_INGEST_REGION_SUBDIVISION_HEADER` as its
  country and subdivision). `KET_GEO_SOURCE=geoip` ignores geo headers; `headers` never uses the GeoIP file.

  The compiled config is one `:persistent_term` snapshot per node, rebuilt when the settings or ranges change
  (`Ket.Config.Instance.update/1` applies a change on every node; `Ket.Proxy.Ranges` puts new ranges on every node),
  so a change needs no restart.
  """
  use Boundary,
    deps: [Ket.Config, Ket.Egress, Ket.Error, Ket.Repo],
    exports: [CIDR, Parse, Presets, Ranges, Jobs.RefreshRanges]

  require Logger

  alias Ket.Config.Instance
  alias Ket.Proxy.{CIDR, Parse, Presets, Ranges}

  @snapshot {__MODULE__, :snapshot}
  @settings ~w(trusted_proxies client_ip_headers geo_headers geo_source proxy_ranges_auto_update geo_custom_headers
               ingest_trusted_proxies ingest_region_header ingest_region_subdivision_header)a
  @text_fields [
    :region,
    :city,
    :continent,
    :latitude,
    :longitude,
    :postal_code,
    :timezone,
    :metro_code
  ]
  @max_text 128

  @typedoc """
  The answer for one request: the socket `peer`, whether it is `trusted`, the presets whose ranges hold it, the
  `header` that gave the `client` address (nil: the peer), the forwarded `scheme` (nil: the socket's) and the CDN
  `geo` fields (nil: none).
  """
  @type result :: %{
          peer: :inet.ip_address(),
          trusted: boolean(),
          presets: [String.t()],
          preset: String.t() | nil,
          header: String.t() | nil,
          client: :inet.ip_address(),
          scheme: String.t() | nil,
          geo: map() | nil
        }

  @doc "Oban contribution (`Ket.Jobs`): the daily range refresh."
  def jobs, do: [crontab: [Ket.Proxy.Jobs.RefreshRanges.cron()]]

  @doc false
  # boot start function (`Ket.Boot`): stored ranges, and the deprecation warning of the old variable
  def load do
    if deprecated_alias?() do
      Logger.warning(
        "KET_INGEST_TRUSTED_PROXIES is deprecated: use KET_TRUSTED_PROXIES (it now applies to the whole public listener)"
      )
    end

    Ranges.load()
  end

  @doc "Resolves the client of a request from its socket `peer` and headers (`[{lowercase name, value}]`)."
  @spec resolve(:inet.ip_address(), [{String.t(), String.t()}]) :: result()
  def resolve(peer, headers) do
    s = snapshot()

    if CIDR.member?(s.trusted, peer) do
      in_presets = for {name, set} <- s.presets, CIDR.member?(set, peer), do: name
      {client, header, proto} = client(s, peer, headers, in_presets)

      %{
        peer: peer,
        trusted: true,
        presets: in_presets,
        preset: List.first(in_presets),
        header: header,
        client: client,
        scheme: proto || scheme(headers),
        geo: geo(s, in_presets, headers)
      }
    else
      %{
        peer: peer,
        trusted: false,
        presets: [],
        preset: nil,
        header: nil,
        client: peer,
        scheme: nil,
        geo: nil
      }
    end
  end

  @doc "Whether `ip` is in the effective trusted list."
  @spec trusted?(:inet.ip_address()) :: boolean()
  def trusted?(ip), do: CIDR.member?(snapshot().trusted, ip)

  @doc "`KET_GEO_SOURCE`: `:headers_then_geoip` (default), `:geoip` or `:headers`."
  @spec geo_source() :: :headers_then_geoip | :geoip | :headers
  def geo_source, do: Application.get_env(:ket, :boot, [])[:geo_source] || :headers_then_geoip

  @doc "A `result/0` as JSON-ready text fields (`/_ket/whoami`, `proxy_settings.get`)."
  @spec describe(result()) :: map()
  def describe(r) do
    %{
      peer: ntoa(r.peer),
      trusted: r.trusted,
      preset: r.preset,
      presets: r.presets,
      header: r.header,
      client_ip: ntoa(r.client),
      scheme: r.scheme,
      geo: r.geo
    }
  end

  @doc "An address tuple as text."
  @spec ntoa(:inet.ip_address()) :: String.t()
  def ntoa(ip), do: ip |> :inet.ntoa() |> to_string()

  # -- settings ------------------------------------------------------------------------------------------------------

  @doc "The instance setting keys that configure the proxy (env var, effective value and source each)."
  @spec setting_keys() :: [atom()]
  def setting_keys, do: @settings

  @doc """
  The settings, the effective trust list per preset with range status, the effective header order and geo mapping
  (`proxy_settings.get`).
  """
  @spec view() :: map()
  def view do
    s = snapshot()
    keys = Enum.map(@settings, &Atom.to_string/1)
    ranges = Ranges.data()

    %{
      settings: Enum.filter(Instance.view(), &(&1.key in keys)),
      trusted_cidrs: s.cidrs,
      presets:
        for name <- Presets.names() do
          spec = Presets.get(name)
          active = name in s.active

          %{
            name: name,
            active: active,
            ranges: range_count(s, name, spec),
            source: range_source(spec, ranges.status[name]),
            fetched_at: ranges.status[name][:fetched_at],
            error: ranges.status[name][:error],
            headers: spec.headers,
            geo: spec.geo
          }
        end,
      client_ip_headers: s.headers,
      geo_headers: s.geo,
      geo_source: Atom.to_string(s.source),
      auto_update: Ranges.auto_update?(),
      deprecated_alias: deprecated_alias?()
    }
  end

  defp deprecated_alias?,
    do: String.trim(System.get_env("KET_INGEST_TRUSTED_PROXIES") || "") != ""

  defp range_count(s, name, spec) do
    case List.keyfind(s.presets, name, 0) do
      {_, set} -> CIDR.size(set)
      nil when spec.ranges == :fetched -> length(Ranges.list(name))
      nil when is_list(spec.ranges) -> length(spec.ranges)
      nil -> 0
    end
  end

  defp range_source(%{ranges: :fetched}, status), do: (status || %{})[:source] || "bundled"
  defp range_source(%{ranges: :listed}, _), do: "listed"
  defp range_source(_, _), do: "fixed"

  @doc "Stores proxy settings (the `Ket.Config.Instance` keys of `setting_keys/0`), applied on every node."
  @spec update(map()) :: {:ok, map()} | {:error, Ket.Error.t()}
  def update(changes) do
    case Instance.update(Map.take(changes, @settings)) do
      {:ok, diff} -> {:ok, diff}
      {:error, msg} -> {:error, Ket.Error.new(:invalid_input, msg)}
    end
  end

  @doc """
  Fetches the preset ranges now (`Ket.Proxy.Ranges.fetch_all/1`, outside any transaction); refused when
  auto-update is off. Pass the result to `commit_ranges/1`.
  """
  @spec fetch_ranges() :: {:ok, map()} | {:error, Ket.Error.t()}
  def fetch_ranges do
    if Ranges.auto_update?(),
      do: {:ok, Ranges.fetch_all()},
      else:
        {:error,
         Ket.Error.new(
           :unavailable,
           "KET_PROXY_RANGES_AUTO_UPDATE is false: the bundled range snapshot is used"
         )}
  end

  @doc "Stores and applies fetched ranges on every node (`Ket.Proxy.Ranges.commit/1`)."
  @spec commit_ranges(map()) :: {:ok, Ranges.t()} | {:error, Ket.Error.t()}
  def commit_ranges(results) do
    case Ranges.commit(results) do
      {:ok, d} ->
        {:ok, d}

      {:error, failed} ->
        {:error,
         Ket.Error.new(:upstream_error, "no range list could be fetched", %{failed: failed})}
    end
  end

  # -- snapshot ------------------------------------------------------------------------------------------------------

  @doc false
  # the compiled config of this node; rebuilt when the config or the ranges version changes
  def snapshot do
    key = config_key()

    case :persistent_term.get(@snapshot, nil) do
      {^key, snap} ->
        snap

      _ ->
        snap = compile(key)
        :persistent_term.put(@snapshot, {key, snap})
        snap
    end
  end

  defp config_key do
    boot = Application.get_env(:ket, :boot, [])
    ingest = Application.get_env(:ket, :ingest, [])

    # the `railway` preset trusts every public peer, so only on Railway (KET_RAILWAY=off drops it) and only without a
    # TCP proxy, which reaches the container past the HTTP edge (27 §4, §9.1); a manual `railway` entry is ignored
    rw = Application.get_env(:ket, Ket.Railway, [])[:env]
    railway = if rw && rw[:tcp_proxy_domain] == nil, do: ["railway"], else: []
    entries = Enum.reject(boot[:trusted_proxies] || [], &(String.trim(&1) == "railway"))

    {entries ++ railway,
     Enum.reject(ingest[:trusted_proxies] || [], &(String.trim(&1) == "railway")),
     boot[:client_ip_headers] || ["auto"], boot[:geo_headers] || :auto, geo_source(),
     boot[:geo_custom_headers] || [], ingest[:region_header], ingest[:region_subdivision_header],
     Ranges.data().version}
  end

  defp compile({entries, legacy, headers, geo, source, custom, region_h, sub_h, _version}) do
    names = Presets.names()

    {active, cidrs} =
      (entries ++ legacy) |> Enum.map(&String.trim/1) |> Enum.split_with(&(&1 in names))

    active = Enum.filter(names, &(&1 in active))
    cidrs = Enum.uniq(cidrs)

    presets = for name <- active, do: {name, CIDR.compile(preset_list(name, cidrs))}

    %{
      trusted: CIDR.compile(cidrs ++ Enum.flat_map(active, &preset_list(&1, cidrs))),
      cidrs: cidrs,
      active: active,
      presets: presets,
      headers: header_order(headers, active),
      geo: geo_mode(geo),
      custom: custom_mapping(custom, region_h, sub_h),
      source: source
    }
  end

  defp preset_list(name, cidrs) do
    case Presets.get(name).ranges do
      :fetched -> Ranges.list(name)
      :listed -> cidrs
      fixed -> fixed
    end
  end

  defp header_order(headers, active) when headers in [[], ["auto"]] do
    Enum.uniq(Enum.flat_map(active, &Presets.get(&1).headers)) ++ ["forwarded", "x-forwarded-for"]
  end

  defp header_order(headers, _active), do: Enum.map(headers, &String.downcase/1)

  defp geo_mode(mode) when is_atom(mode), do: Atom.to_string(mode)
  defp geo_mode(mode), do: mode

  # KET_GEO_CUSTOM_HEADERS `field=header` pairs; the old region header vars fill country and subdivision
  defp custom_mapping(pairs, region_h, sub_h) do
    names = Map.new(Presets.geo_fields(), &{Atom.to_string(&1), &1})

    base =
      for {f, h} <- [country_code: region_h, region_code: sub_h],
          is_binary(h) and h != "",
          do: {f, String.downcase(h)}

    listed =
      for pair <- pairs,
          [f, h] <- [String.split(pair, "=", parts: 2)],
          field = names[f |> String.trim() |> String.downcase()],
          field != nil,
          do: {field, h |> String.trim() |> String.downcase()}

    Keyword.merge(base, listed)
  end

  # -- client --------------------------------------------------------------------------------------------------------

  defp client(s, peer, headers, in_presets) do
    trusted? = &CIDR.member?(s.trusted, &1)

    Enum.find_value(s.headers, {peer, nil, nil}, fn h ->
      case from_header(h, headers, s, in_presets, trusted?) do
        {:ok, ip, proto} -> {ip, h, proto}
        {:unknown, ip, proto} -> unknown_client(ip || peer, h, proto)
        :none -> nil
      end
    end)
  end

  defp unknown_client(ip, h, proto) do
    :telemetry.execute([:ket, :proxy, :unknown_client], %{count: 1}, %{header: h})
    {ip, h, proto}
  end

  defp from_header("forwarded", headers, _s, _in, trusted?) do
    case values(headers, "forwarded") do
      [] -> :none
      vs -> vs |> Parse.forwarded() |> Parse.walk(trusted?)
    end
  end

  defp from_header("x-forwarded-for", headers, _s, _in, trusted?) do
    case values(headers, "x-forwarded-for") do
      [] -> :none
      vs -> vs |> Parse.xff() |> Enum.map(&{&1, nil}) |> Parse.walk(trusted?)
    end
  end

  # Cloudflare sets CF-Connecting-IPv6 only with Pseudo IPv4 (CF-Connecting-IP then in 240.0.0.0/4); otherwise a
  # visitor-sent value might pass through, so it is ignored
  defp from_header("cf-connecting-ipv6" = h, headers, s, in_presets, trusted?) do
    case Parse.addr(last(headers, "cf-connecting-ip")) do
      {:ok, {a, _, _, _}} when a >= 240 -> dedicated(h, headers, s, in_presets, trusted?)
      _ -> :none
    end
  end

  defp from_header(h, headers, s, in_presets, trusted?),
    do: dedicated(h, headers, s, in_presets, trusted?)

  defp dedicated(h, headers, s, in_presets, _trusted?) do
    with true <- owned?(Presets.owners(h), s.active, in_presets),
         v when is_binary(v) <- last(headers, h),
         {:ok, ip} <-
           if(h == "cloudfront-viewer-address", do: Parse.viewer_address(v), else: Parse.addr(v)) do
      {:ok, ip, nil}
    else
      _ -> :none
    end
  end

  # a header (or geo mapping) of an active preset is honoured only from that preset's ranges; one no active
  # preset owns is the operator's explicit choice and is honoured from any trusted peer
  defp owned?(owners, active, in_presets) do
    case Enum.filter(owners, &(&1 in active)) do
      [] -> true
      owning -> Enum.any?(owning, &(&1 in in_presets))
    end
  end

  # X-Forwarded-Proto / CloudFront-Forwarded-Proto: the first (client-facing) entry
  defp scheme(headers) do
    Enum.find_value(["x-forwarded-proto", "cloudfront-forwarded-proto"], fn h ->
      with v when is_binary(v) <- first(headers, h),
           p when p in ["http", "https"] <-
             v |> String.split(",") |> hd() |> String.trim() |> String.downcase() do
        p
      else
        _ -> nil
      end
    end)
  end

  # -- geo -----------------------------------------------------------------------------------------------------------

  defp geo(%{source: :geoip}, _in, _headers), do: nil

  defp geo(s, in_presets, headers) do
    case mapping(s, in_presets) do
      {name, fields} when fields != [] -> read_geo(name, fields, headers)
      _ -> nil
    end
  end

  defp mapping(%{geo: "off"}, _in), do: nil
  defp mapping(%{geo: "custom"} = s, _in), do: {"custom", s.custom}

  defp mapping(%{geo: "auto"} = s, in_presets) do
    case Enum.find(in_presets, &Presets.get(&1).geo) do
      nil -> {"custom", s.custom}
      name -> geo_preset(Presets.get(name).geo)
    end
  end

  defp mapping(s, in_presets) do
    if owned?(
         Enum.filter(Presets.names(), &(Presets.get(&1).geo == s.geo)),
         s.active,
         in_presets
       ),
       do: geo_preset(s.geo)
  end

  defp geo_preset(name), do: {name, Presets.geo(name) || []}

  defp read_geo(name, fields, headers) do
    decode? = Presets.percent_encoded?(name)

    geo =
      for {field, h} <- fields,
          v = last(headers, h),
          is_binary(v),
          clean = clean(field, v, decode?),
          clean != nil,
          into: %{},
          do: {field, clean}

    if geo == %{}, do: nil, else: geo
  end

  defp clean(:country_code, v, _) do
    c = v |> String.trim() |> String.upcase()
    if c =~ ~r/\A[A-Z]{2}\z/ and c not in ["XX", "T1"], do: c
  end

  defp clean(:region_code, v, _) do
    c = v |> String.trim() |> String.upcase()
    c = c |> String.split("-") |> List.last()
    if c =~ ~r/\A[A-Z0-9]{1,3}\z/, do: c
  end

  defp clean(field, v, decode?) when field in @text_fields do
    v = String.trim(if decode? and field in [:city, :region], do: percent_decode(v), else: v)

    if v != "" and byte_size(v) <= @max_text and String.valid?(v) and
         not String.match?(v, ~r/[[:cntrl:]]/u),
       do: v
  end

  defp percent_decode(v) do
    URI.decode(v)
  rescue
    ArgumentError -> v
  end

  # -- headers -------------------------------------------------------------------------------------------------------

  defp values(headers, name), do: for({^name, v} <- headers, do: v)

  # the last value: a proxy that appends its header puts it after any the client sent
  defp last(headers, name),
    do: Enum.reduce(headers, nil, fn {k, v}, acc -> if k == name, do: v, else: acc end)

  defp first(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)
end
