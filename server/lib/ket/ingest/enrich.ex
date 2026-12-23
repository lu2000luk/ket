defmodule Ket.Ingest.Enrich do
  @moduledoc """
  Per-event enrichment between consent and the WAL (02 §6.5). Pure apart from the ETS reads of the lookups
  (`Ket.Ingest.Geo`, `Ket.Ingest.UA`, `Ket.Ingest.Bots`).

  Done earlier in `Ket.Ingest`: `received_at` (step 1), the skew shift (step 2, `offset/3` computes it), the
  timestamp bounds and the retention drop (step 3). Identity columns (step 4) and the `$heatmap` split (step 9)
  belong to `Ket.Ingest.Rows`. Here, per event:

    * client (step 5): the key's bound client, else the `$client` slug through the project's clients;
    * IP (§3.4): the client address the edge resolved (socket peer, or `X-Forwarded-For` past trusted proxies);
      `$ip` replaces it only for `ket_sk_` traffic. Stored per `store_ip`: `none` (default), `full`, `truncated`
      (/24, /48). `$ip` never stays in `properties`;
    * geo unless `$geoip_disable` is true; UA parse when `$os` is absent, from `$user_agent` or, for publishable
      keys (browsers), the request UA; bot class through `Ket.Ingest.Bots` (`$webdriver`/`$headless` count as
      `automation`), `bot_policy: drop` drops it (`bot_dropped`). A server key's socket peer is the customer
      backend, so it is never bot-classified by IP;
    * URL parsing (§3.6): `host`, `pathname`, `utm_*` from `$current_url` (an explicit `$host`/`$pathname`/`utm_*`
      property wins), click ids and `utm_id` into `properties.$gclid` etc., `referring_domain` from `$referrer`;
    * promotion (step 7, §3.3): the context keys become columns and leave `properties`; `$user_agent` is dropped.
      `device_type` is lower-cased and checked against the project registry (01 §4.8): unknown values are kept,
      pattern violations stored as `other`, both with warning `unknown_registry_value`;
    * built-ins (`Ket.Events.Builtin`): an unknown `$` name warns `unknown_builtin`, a built-in without a required
      property `missing_builtin_property`; ids: a `$device_id` that is not a non-empty string of at most 200 bytes
      is dropped with `invalid_device_id`, a `session_id` that is not a UUIDv7 or whose start is more than 1 h after
      the event or 25 h before it warns `invalid_session_id` (kept);
    * geo from a trusted proxy's CDN geo headers (`Ket.Proxy`, 12 §3.4, publishable keys only): per field a header
      wins over the IP database, which fills the missing fields only for the same country (`KET_GEO_SOURCE`
      `geoip` ignores the headers, `headers` never reads the database). An explicit `$geo_country` /
      `$geoip_country_code` property (two letters, any case) fills the country only when neither gives one (no
      database, no address, or `$geoip_disable`), so an end user cannot override the trusted sources;
    * governance (step 8, §13, `Ket.Ingest.EnvConfig`), here on both formats (the KPK path hands decoded JSON text,
      so one Elixir implementation serves both and the NIF stays a decoder): a `blocked_events` name or one outside
      `event_allowlist` is dropped (`blocked_event`); keys outside `property_allowlist` leave `properties` (`$`
      keys always stay: SDK context); `pii` keys of `properties`, `set` and `set_once` are replaced by
      `HMAC-SHA256(pii_key, value)` (hex; a non-string value is hashed as its JSON text) or removed, warning
      `pii_hashed` once per event; under `strict_schema` a name neither verified nor built-in gets
      `properties.$unverified = true`. Warning samples and live-tail rows come from these governed events;
      `redact/2` governs the events dropped before enrichment;
    * PII (06 §5.4.2, `Ket.Compliance.PII`, the env's `pii_policy`): string values of `properties`, `set` and
      `set_once` are scanned before anything reads them (so URL columns, UTM and click ids see the scrubbed values),
      except tagged (`pii`) keys, request facts and the technical context keys (`$os`, `$app_version`, ...: a
      version like `1.2.3.4` is not an IP). Contact values stay in the person traits `$email`/`email`/`$phone`/
      `phone`. `redact`/`hash`/`drop_property` warn `pii_redacted` once per event, `drop_event` drops it
      (`pii_dropped`), `flag_only` adds `properties.$pii_detected` (detector names). Findings are counted and sampled
      (`Ket.Compliance.PII.Findings`, ref = the event uuid);
    * privacy (06 §5.4.1, `Ket.Compliance.Privacy`): `geo_precision` cuts the GeoIP columns (`region` drops the
      city, `country` region and city, `none` all); `ua_mode: full` keeps the raw UA in `properties.$user_agent`;
    * `retention_days` (step 10), `received_at`, `ts_offset_ms`.

  Input events may already be `{event, group columns}` from `Ket.Groups.enrich/2` (step 7's group keys); those
  columns are kept. The output is the WAL form `{event, columns}` of `Ket.Ingest.Rows`.
  """
  import Bitwise

  alias Ket.Compliance.{PII, Privacy}
  alias Ket.Compliance.PII.Findings
  alias Ket.Events.Builtin
  alias Ket.Ingest.{Bots, EnvConfig, Geo, JSON, UA}

  @promoted %{
    "$os" => :os,
    "$os_version" => :os_version,
    "$browser" => :browser,
    "$browser_version" => :browser_version,
    "$device_type" => :device_type,
    "$device_model" => :device_model,
    "$device_manufacturer" => :device_manufacturer,
    "$app_version" => :app_version,
    "$app_build" => :app_build,
    "$app_namespace" => :app_namespace,
    "$lib" => :lib,
    "$lib_version" => :lib_version,
    "$locale" => :locale,
    "$timezone" => :timezone,
    "$current_url" => :url,
    "$host" => :host,
    "$pathname" => :pathname,
    "$referrer" => :referrer,
    "$screen_name" => :screen_name
  }
  # read here, never stored as properties
  @stripped Map.keys(@promoted) ++ ~w($device_id $ip $user_agent $geoip_disable)
  @utm ~w(utm_source utm_medium utm_campaign utm_content utm_term)a
  # utm_id: the ad campaign id `ad_spend.report` maps spend by (22 §10.2)
  @click_ids ~w(gclid gbraid wbraid fbclid msclkid ttclid li_fat_id twclid utm_id)
  @ua_fields [:browser, :browser_version, :os, :os_version, :device_type]
  @geo_fields [:country_code, :region, :city]
  # an ISO 3166-1 alpha-2 country the app or a server SDK states (kept in `properties`)
  @country_keys ~w($geo_country $geoip_country_code)
  # not scanned for PII at the top level of props: request facts, ids and technical context (versions look like IPv4
  # addresses); the same names nested in app data are scanned
  @scan_skip MapSet.new(
               ~w($os $os_version $browser $browser_version $device_type $device_model $device_manufacturer
                  $app_version $app_build $app_namespace $lib $lib_version $locale $timezone $ip $user_agent
                  $device_id $session_id $window_id $pageview_id $insert_id $anon_distinct_id $client
                  $geoip_disable $pii_detected $groups)
             )
  # flag exposure keys (`$flag`, `$variant`): skipped too unless the env's PII rules set `skip_flag_props: false`
  # (owner ruling 2026-12-08: flag and variant keys can look like card numbers)
  @scan_skip_flags MapSet.union(@scan_skip, MapSet.new(~w($flag $variant)))
  @registry_key ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @int32 2_147_483_647
  @max_ip_text 64
  @max_id 200
  @hour_ms 3_600_000
  # a session rotates at 24 h (§3.2); an hour of slack for clocks
  @max_session_ms 25 * 3_600_000

  @typedoc """
  Request facts: `ip` the resolved client address (text), `user_agent` the request header, `received_at` epoch ms,
  `ts_offset_ms` the skew shift already applied to every `ts`.
  """
  @type meta :: %{
          required(:env_id) => String.t(),
          required(:key_kind) => :pk | :sk,
          required(:received_at) => integer(),
          optional(:key_id) => String.t(),
          optional(:ip) => String.t() | nil,
          optional(:user_agent) => String.t() | nil,
          optional(:ts_offset_ms) => integer(),
          optional(:region) => String.t() | nil,
          optional(:geo) => map() | nil
        }

  @doc """
  Skew correction (02 §6.5 step 2): `received_at - sent_at` when it is at least `threshold` ms either way, else 0,
  so an honest clock's `ts` is the same on every retry (§6.7). No `sent_at`: 0.
  """
  @spec offset(integer(), integer() | nil, non_neg_integer()) :: integer()
  def offset(received_at, sent_at, threshold) when is_integer(sent_at) and sent_at > 0 do
    o = received_at - sent_at
    if abs(o) >= threshold, do: o, else: 0
  end

  def offset(_received_at, _sent_at, _threshold), do: 0

  @doc "The promoted context keys and their `events` columns (§3.3, step 7)."
  @spec promoted() :: %{String.t() => atom()}
  def promoted, do: @promoted

  @doc "The properties taken from a page URL's query (§3.6)."
  @spec click_ids() :: [String.t()]
  def click_ids, do: Enum.map(@click_ids, &("$" <> &1))

  @doc """
  Enriches the accepted events of one request: the WAL rows in order and the per-event warnings `{code, event}`
  (for a dropped event, the event as `redact/2` leaves it, so warning samples never carry the IP or PII). Never
  raises.
  Option `geo_db`: the `locus` loader id of the City database (default `Ket.Ingest.Geo`'s; tests load fixtures).
  """
  @spec run([Ket.Ingest.event()], EnvConfig.t(), meta(), keyword()) ::
          {[{Ket.Ingest.event(), map()}], [{atom(), Ket.Ingest.event()}]}
  def run(events, cfg, meta, opts \\ []) do
    req = cfg |> request(meta) |> Map.put(:geo_db, opts[:geo_db])

    {rows, ws} =
      Enum.reduce(events, {[], []}, fn ev, {rows, ws} ->
        case event(ev, cfg, req) do
          {:drop, code, ev} -> {rows, [{code, redact(ev, cfg)} | ws]}
          {{ev, _} = row, codes} -> {[row | rows], for(c <- codes, do: {c, ev}) ++ ws}
        end
      end)

    {Enum.reverse(rows), Enum.reverse(ws)}
  end

  @doc "`ev` without the request facts enrichment reads from its properties (`$ip`, `$user_agent`)."
  @spec scrub(Ket.Ingest.event()) :: Ket.Ingest.event()
  def scrub(ev) do
    props = decode(elem(ev, 8))
    clean = Map.drop(props, ~w($ip $user_agent))
    if clean == props, do: ev, else: put_elem(ev, 8, encode(clean))
  end

  @doc "`scrub/1`, then the env's PII policy on `properties`, `set` and `set_once` (for warning samples)."
  @spec redact(Ket.Ingest.event(), EnvConfig.t()) :: Ket.Ingest.event()
  def redact(ev, cfg) do
    ev = scrub(ev)
    {ev, _props, _findings} = scan(ev, decode(elem(ev, 8)), cfg)
    if cfg.pii == %{}, do: ev, else: elem(pii_event(ev, decode(elem(ev, 8)), cfg), 0)
  end

  defp request(cfg, meta) do
    {:ok, env} = Ket.ID.decode(meta.env_id, "env")

    %{
      env_id: meta.env_id,
      sk?: meta.key_kind == :sk,
      import?: is_binary(meta[:source]),
      # a trusted proxy's geo headers (publishable keys: the request is the end user's)
      header_geo: if(meta.key_kind == :pk, do: header_geo(meta)),
      geoip?: Ket.Proxy.geo_source() != :headers,
      env: env,
      ip: parse_ip(meta[:ip]),
      # a server key's request UA is its SDK's, not the end user's
      ua: if(meta.key_kind == :pk, do: str(meta[:user_agent])),
      client: Map.get(cfg.key_clients, meta[:key_id]),
      common: %{
        received_at: DateTime.from_unix!(meta.received_at, :millisecond),
        ts_offset_ms: (meta[:ts_offset_ms] || 0) |> max(-@int32 - 1) |> min(@int32),
        retention_days: min(cfg.retention_days, 0xFFFF),
        # `$flag_exposure` rows follow their own kind (06 §5.5.1)
        flag_retention_days: min(cfg.retention["flag_exposures"] || cfg.retention_days, 0xFFFF)
      }
    }
  end

  # `Ket.Groups.enrich/2` ran first: its group columns join ours
  defp event({ev, %{} = groups}, cfg, req) do
    case event(ev, cfg, req) do
      {{ev, cols}, codes} -> {{ev, Map.merge(cols, groups)}, codes}
      drop -> drop
    end
  end

  defp event(ev, cfg, req) do
    if blocked?(elem(ev, 0), cfg), do: {:drop, :blocked_event, ev}, else: enrich(ev, cfg, req)
  end

  # built-ins (identity, flag exposures, ...) pass an allowlist; `blocked_events` can still drop them
  defp blocked?(name, cfg) do
    MapSet.member?(cfg.blocked_events, name) or
      (cfg.event_allowlist != nil and not MapSet.member?(cfg.event_allowlist, name) and
         not Builtin.builtin?(name))
  end

  defp enrich(ev, cfg, req) do
    props = decode(elem(ev, 8))
    {ip, user_ip?} = event_ip(props, req)
    ua = str(props["$user_agent"]) || req.ua
    is_bot = bot(props, ua, if(user_ip?, do: ip))

    if is_bot > 0 and cfg.bot_policy == :drop do
      {:drop, :bot_dropped, ev}
    else
      {ev, props, findings} = scan(ev, props, cfg)
      Findings.record(req.env_id, :event_props, ref(elem(ev, 7)), findings)

      if PII.drop_event?(findings),
        do: {:drop, :pii_dropped, ev},
        else: enrich(ev, props, findings, cfg, {req, ip, ua, is_bot})
    end
  end

  defp enrich(ev, props, findings, cfg, {req, ip, ua, is_bot}) do
    # the PII policy reaches the promoted columns too; a governed URL yields no host, path, UTM or click ids
    {col_props, _} = pii(props, cfg)
    page = page(props, cfg)
    query = query(page)
    slug_client = if req.client == nil, do: Map.get(cfg.clients, props["$client"])

    {cols, codes} =
      ua_columns(props, ua)
      |> Map.merge(url_columns(page, query, col_props))
      |> Map.merge(property_columns(col_props))
      |> Map.merge(Privacy.geo(geo(props, ip, req), cfg.privacy))
      |> Map.reject(fn {_, v} -> v == nil end)
      |> device_type(cfg)

    {device_id, device_codes} = device(props, req.env)

    cols =
      cols
      |> Map.merge(req.common)
      |> Map.merge(%{
        is_bot: is_bot,
        ip: stored_ip(ip, cfg.store_ip),
        client_id: req.client || slug_client,
        device_id: device_id
      })
      |> Map.reject(fn {_, v} -> v == nil end)

    stripped = if slug_client, do: ["$client" | @stripped], else: @stripped

    clean =
      props
      |> Map.drop(stripped)
      |> raw_ua(ua, cfg.privacy)
      |> Map.merge(click_ids(query), fn _, v, _ -> v end)
      |> allowlist(cfg.property_allowlist)
      |> unverified(elem(ev, 0), cfg)

    ev = if clean == props, do: ev, else: put_elem(ev, 8, encode(clean))
    {ev, pii_codes} = pii_event(ev, clean, cfg)

    codes =
      codes ++
        device_codes ++
        pii_codes ++
        redacted(findings) ++ session(elem(ev, 4), elem(ev, 1)) ++ builtin(elem(ev, 0), props)

    {{ev, cols}, codes}
  end

  # -- PII scan (06 §5.4.2): properties, set and set_once, before anything reads them

  defp scan(ev, props, cfg) do
    policy = cfg.pii_policy

    skip = if policy.skip_flag_props, do: @scan_skip_flags, else: @scan_skip
    skip = if cfg.pii == %{}, do: skip, else: MapSet.union(skip, MapSet.new(Map.keys(cfg.pii)))

    {new_props, fp} = PII.scrub(props, :event_props, policy, top_skip: skip)
    {set, fs} = scan_text(elem(ev, 9), policy, skip, "$set")
    {once, fo} = scan_text(elem(ev, 10), policy, skip, "$set_once")

    case fp ++ fs ++ fo do
      [] ->
        {ev, props, []}

      findings ->
        new_props =
          case PII.flagged(findings) do
            [] -> new_props
            flagged -> Map.put(new_props, "$pii_detected", flagged)
          end

        ev = ev |> put_elem(9, set) |> put_elem(10, once)
        ev = if new_props == props, do: ev, else: put_elem(ev, 8, encode(new_props))
        {ev, new_props, findings}
    end
  end

  defp scan_text(text, policy, skip, at) when is_binary(text) do
    case PII.scrub(decode(text), :event_props, policy, top_skip: skip) do
      {_, []} -> {text, []}
      {m, fs} -> {encode(m), for(f <- fs, do: %{f | path: [at | f.path]})}
    end
  end

  defp scan_text(other, _policy, _skip, _at), do: {other, []}

  defp redacted(findings) do
    if Enum.any?(findings, &(&1.action in [:redact, :hash, :drop_property])),
      do: [:pii_redacted],
      else: []
  end

  defp ref(<<_::128>> = uuid), do: Ecto.UUID.cast!(uuid)
  defp ref(_), do: nil

  defp raw_ua(props, ua, %{ua_mode: :full}) when is_binary(ua),
    do: Map.put(props, "$user_agent", ua)

  defp raw_ua(props, _ua, _privacy), do: props

  # -- IP (§3.4): the stored form is IPv6 (IPv4-mapped)

  defp event_ip(%{"$ip" => v}, %{sk?: true}), do: {parse_ip(v), true}
  defp event_ip(_props, %{sk?: sk?, ip: ip}), do: {ip, not sk?}

  defp parse_ip(v) when is_binary(v) and byte_size(v) <= @max_ip_text do
    case :inet.parse_strict_address(:erlang.binary_to_list(v)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, a, b}} -> {a >>> 8, a &&& 0xFF, b >>> 8, b &&& 0xFF}
      {:ok, ip} -> ip
      _ -> nil
    end
  end

  defp parse_ip(_), do: nil

  defp stored_ip(_ip, :none), do: nil
  defp stored_ip(nil, _mode), do: nil
  defp stored_ip({a, b, c, d}, :full), do: v6({a, b, c, d})
  defp stored_ip({a, b, c, _}, :truncated), do: v6({a, b, c, 0})
  defp stored_ip({a, b, c, _, _, _, _, _}, :truncated), do: {a, b, c, 0, 0, 0, 0, 0}
  defp stored_ip(ip, :full), do: ip

  defp v6({a, b, c, d}), do: {0, 0, 0, 0, 0, 0xFFFF, a <<< 8 ||| b, c <<< 8 ||| d}

  # -- lookups (step 6)

  # the SDK automation flags rank like a headless UA: below a known bot, above a datacenter IP
  defp bot(props, ua, ip) do
    reason = Bots.classify(ua, ip)
    flagged? = props["$webdriver"] == true or props["$headless"] == true
    Bots.code(if flagged? and reason in [nil, "datacenter"], do: "automation", else: reason)
  end

  # a trusted proxy's geo headers, then the IP database: per field a header wins, the database fills the missing
  # fields only when it names the same country (a VPN exit and a CDN country must not mix into a wrong city, 12 §3.4);
  # an explicit country property (client-controlled) only fills a missing country, also under `$geoip_disable`
  defp geo(props, ip, req) do
    case located(props, ip, req) do
      %{country_code: c} = g when is_binary(c) ->
        g

      g ->
        case explicit_country(props) do
          nil -> g
          c -> g |> Map.put(:country_code, c) |> Map.merge(source_geo(props, req))
        end
    end
  end

  # an analytics import is a server path: the source tool resolved the region and city itself (12 §9.3)
  defp source_geo(props, %{import?: true}) do
    %{region: str(props["$geo_region"]), city: str(props["$geo_city"])}
  end

  defp source_geo(_props, _req), do: %{}

  defp located(%{"$geoip_disable" => true}, _ip, _req), do: %{}

  defp located(props, ip, %{header_geo: %{country_code: c} = h} = req) when is_binary(c),
    do: same_country(geo_columns(props, ip, req), h)

  defp located(props, ip, req), do: geo_columns(props, ip, req)

  defp same_country(%{country_code: c} = g, %{country_code: c} = h), do: Map.merge(g, h)
  defp same_country(_g, h), do: h

  # the CDN fields events keep (lat/long, postal code, timezone and continent are dropped, 06 §5.4)
  defp header_geo(%{geo: %{} = geo}) do
    case country(geo[:country_code]) do
      nil -> nil
      c -> geo |> Map.take(@geo_fields) |> Map.put(:country_code, c)
    end
  end

  defp header_geo(meta) do
    case country(meta[:region]) do
      nil -> nil
      c -> %{country_code: c}
    end
  end

  defp explicit_country(props) do
    Enum.find_value(@country_keys, fn k ->
      with <<_::binary-2>> = v <- props[k],
           u = String.upcase(v, :ascii),
           true <- Regex.match?(~r/\A[A-Z]{2}\z/, u) do
        country(u)
      else
        _ -> nil
      end
    end)
  end

  defp country(<<c::binary-2>>) when c not in ["XX", "T1"], do: c
  defp country(<<c::binary-2, "-", _::binary>>) when c not in ["XX", "T1"], do: c
  defp country(_), do: nil

  defp geo_columns(%{"$geoip_disable" => true}, _ip, _req), do: %{}
  defp geo_columns(_props, nil, _req), do: %{}
  # KET_GEO_SOURCE=headers: the GeoIP file is never read
  defp geo_columns(_props, _ip, %{geoip?: false}), do: %{}
  defp geo_columns(_props, ip, %{geo_db: nil}), do: ip |> Geo.lookup() |> Map.take(@geo_fields)
  defp geo_columns(_props, ip, %{geo_db: db}), do: ip |> Geo.lookup(db) |> Map.take(@geo_fields)

  defp ua_columns(%{"$os" => _}, _ua), do: %{}
  defp ua_columns(_props, nil), do: %{}
  defp ua_columns(_props, ua), do: ua |> UA.parse() |> Map.take(@ua_fields)

  # -- URL, UTM and referrer (§3.6)

  defp page(_props, %{pii: %{"$current_url" => _}}), do: nil
  defp page(props, _cfg), do: url(props["$current_url"])

  defp url(v) when is_binary(v), do: URI.parse(v)
  defp url(_), do: nil

  defp query(%URI{query: q}) when is_binary(q) do
    case :uri_string.dissect_query(q) do
      # the first occurrence of a parameter wins
      pairs when is_list(pairs) ->
        for {k, v} <- Enum.reverse(pairs), is_binary(k) and is_binary(v), into: %{}, do: {k, v}

      _ ->
        %{}
    end
  catch
    _, _ -> %{}
  end

  defp query(_), do: %{}

  defp url_columns(page, query, props) do
    referrer = url(props["$referrer"])

    for(c <- @utm, v = str(query[Atom.to_string(c)]), into: %{}, do: {c, v})
    |> Map.merge(%{
      host: page && str(page.host),
      pathname: page && str(page.path),
      referring_domain: referrer && str(referrer.host)
    })
  end

  defp click_ids(query), do: for(k <- @click_ids, v = str(query[k]), into: %{}, do: {"$" <> k, v})

  # -- promotion (step 7)

  defp property_columns(props) do
    promoted = for {k, c} <- @promoted, v = scalar(props[k]), into: %{}, do: {c, v}
    for c <- @utm, v = scalar(props[Atom.to_string(c)]), into: promoted, do: {c, v}
  end

  defp device_type(%{device_type: t} = cols, cfg) when is_binary(t) do
    t = String.downcase(t)

    cond do
      not Regex.match?(@registry_key, t) ->
        {%{cols | device_type: "other"}, [:unknown_registry_value]}

      cfg.device_types != nil and not MapSet.member?(cfg.device_types, t) ->
        {%{cols | device_type: t}, [:unknown_registry_value]}

      true ->
        {%{cols | device_type: t}, []}
    end
  end

  defp device_type(cols, _cfg), do: {cols, []}

  defp device(props, env) when is_map(props) do
    case props["$device_id"] do
      nil -> {nil, []}
      v when is_binary(v) and v != "" and byte_size(v) <= @max_id -> {device(v, env), []}
      _ -> {nil, [:invalid_device_id]}
    end
  end

  # a `dev_` id or a UUID as is; any other string hashed to a UUIDv8 (02 §2.1)
  defp device(v, env) when is_binary(v) and v != "" do
    case JSON.uuid(v, "dev") do
      {:ok, bin} ->
        bin

      :error ->
        <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
          :crypto.hash(:sha256, ["ket:dev:v1", env, v])

        <<a::48, 8::4, b::12, 2::2, c::62>>
    end
  end

  defp device(_v, _env), do: nil

  # -- ids and built-ins

  defp session(<<start::48, 7::4, _::76>>, ts)
       when start <= ts + @hour_ms and ts - start <= @max_session_ms,
       do: []

  defp session(<<_::128>>, _ts), do: [:invalid_session_id]
  defp session(_, _ts), do: []

  defp builtin(name, props) do
    case Builtin.check(name, props) do
      nil -> []
      code -> [code]
    end
  end

  # -- governance (step 8)

  defp allowlist(props, nil), do: props

  defp allowlist(props, allowed),
    do:
      Map.filter(props, fn {k, _} ->
        String.starts_with?(k, "$") or MapSet.member?(allowed, k)
      end)

  defp unverified(props, name, %{strict_schema: true} = cfg) do
    if Builtin.builtin?(name) or MapSet.member?(cfg.known_events, name),
      do: props,
      else: Map.put(props, "$unverified", true)
  end

  defp unverified(props, _name, _cfg), do: props

  # `props` is the decoded `properties` of `ev`; `set` / `set_once` are decoded only when a policy exists
  defp pii_event(ev, _props, %{pii: pii}) when pii == %{}, do: {ev, []}

  defp pii_event(ev, props, cfg) do
    {new_props, a?} = pii(props, cfg)
    {set, b?} = pii_text(elem(ev, 9), cfg)
    {once, c?} = pii_text(elem(ev, 10), cfg)

    if a? or b? or c? do
      ev = ev |> put_elem(9, set) |> put_elem(10, once)
      {if(a?, do: put_elem(ev, 8, encode(new_props)), else: ev), [:pii_hashed]}
    else
      {ev, []}
    end
  end

  defp pii_text(text, cfg) when is_binary(text) do
    case pii(decode(text), cfg) do
      {m, true} -> {encode(m), true}
      {_, false} -> {text, false}
    end
  end

  defp pii_text(other, _cfg), do: {other, false}

  defp pii(map, cfg) do
    Enum.reduce(cfg.pii, {map, false}, fn {k, mode}, {m, hit?} ->
      case Map.fetch(m, k) do
        {:ok, _} when mode == :drop -> {Map.delete(m, k), true}
        {:ok, v} -> {Map.put(m, k, hash(cfg.pii_key, v)), true}
        :error -> {m, hit?}
      end
    end)
  end

  defp hash(key, v) when is_binary(v),
    do: :hmac |> :crypto.mac(:sha256, key, v) |> Base.encode16(case: :lower)

  defp hash(key, v), do: hash(key, encode(v))

  # -- helpers

  defp scalar(v) when is_binary(v) and v != "", do: v
  defp scalar(v) when is_integer(v), do: Integer.to_string(v)
  defp scalar(v) when is_float(v), do: Float.to_string(v)
  defp scalar(_), do: nil

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  defp decode(nil), do: %{}

  defp decode(text) do
    case :json.decode(text) do
      %{} = m -> m
      _ -> %{}
    end
  catch
    _, _ -> %{}
  end

  defp encode(v), do: v |> :json.encode() |> IO.iodata_to_binary()
end
