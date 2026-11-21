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
      property wins), click ids into `properties.$gclid` etc., `referring_domain` from `$referrer`;
    * promotion (step 7, §3.3): the context keys become columns and leave `properties`; `$user_agent` is dropped.
      `device_type` is lower-cased and checked against the project registry (01 §4.8): unknown values are kept,
      pattern violations stored as `other`, both with warning `unknown_registry_value`;
    * `retention_days` (step 10), `received_at`, `ts_offset_ms`.

  Input events may already be `{event, group columns}` from `Ket.Groups.enrich/2` (step 7's group keys); those
  columns are kept. The output is the WAL form `{event, columns}` of `Ket.Ingest.Rows`.
  """
  import Bitwise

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
  @click_ids ~w(gclid gbraid wbraid fbclid msclkid ttclid li_fat_id twclid)
  @ua_fields [:browser, :browser_version, :os, :os_version, :device_type]
  @geo_fields [:country_code, :region, :city]
  @registry_key ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @int32 2_147_483_647
  @max_ip_text 64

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
          optional(:ts_offset_ms) => integer()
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

  @doc """
  Enriches the accepted events of one request: the WAL rows in order and the per-event warnings `{code, event}`
  (for a dropped event, the event as `scrub/1` leaves it, so warning samples never carry the IP). Never raises.
  Option `geo_db`: the `locus` loader id of the City database (default `Ket.Ingest.Geo`'s; tests load fixtures).
  """
  @spec run([Ket.Ingest.event()], EnvConfig.t(), meta(), keyword()) ::
          {[{Ket.Ingest.event(), map()}], [{atom(), Ket.Ingest.event()}]}
  def run(events, cfg, meta, opts \\ []) do
    req = cfg |> request(meta) |> Map.put(:geo_db, opts[:geo_db])

    {rows, ws} =
      Enum.reduce(events, {[], []}, fn ev, {rows, ws} ->
        case event(ev, cfg, req) do
          {:drop, code, ev} -> {rows, [{code, scrub(ev)} | ws]}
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

  defp request(cfg, meta) do
    {:ok, env} = Ket.ID.decode(meta.env_id, "env")

    %{
      sk?: meta.key_kind == :sk,
      env: env,
      ip: parse_ip(meta[:ip]),
      # a server key's request UA is its SDK's, not the end user's
      ua: if(meta.key_kind == :pk, do: str(meta[:user_agent])),
      client: Map.get(cfg.key_clients, meta[:key_id]),
      common: %{
        received_at: DateTime.from_unix!(meta.received_at, :millisecond),
        ts_offset_ms: (meta[:ts_offset_ms] || 0) |> max(-@int32 - 1) |> min(@int32),
        retention_days: min(cfg.retention_days, 0xFFFF)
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
    props = decode(elem(ev, 8))
    {ip, user_ip?} = event_ip(props, req)
    ua = str(props["$user_agent"]) || req.ua
    is_bot = bot(props, ua, if(user_ip?, do: ip))

    if is_bot > 0 and cfg.bot_policy == :drop do
      {:drop, :bot_dropped, ev}
    else
      page = url(props["$current_url"])
      query = query(page)
      slug_client = if req.client == nil, do: Map.get(cfg.clients, props["$client"])

      {cols, codes} =
        ua_columns(props, ua)
        |> Map.merge(url_columns(page, query, props))
        |> Map.merge(property_columns(props))
        |> Map.merge(geo_columns(props, ip, req.geo_db))
        |> Map.reject(fn {_, v} -> v == nil end)
        |> device_type(cfg)

      cols =
        cols
        |> Map.merge(req.common)
        |> Map.merge(%{
          is_bot: is_bot,
          ip: stored_ip(ip, cfg.store_ip),
          client_id: req.client || slug_client,
          device_id: device(props["$device_id"], req.env)
        })
        |> Map.reject(fn {_, v} -> v == nil end)

      stripped = if slug_client, do: ["$client" | @stripped], else: @stripped

      clean =
        props
        |> Map.drop(stripped)
        |> Map.merge(click_ids(query), fn _, v, _ -> v end)
        |> governance(cfg)

      ev = if clean == props, do: ev, else: put_elem(ev, 8, encode(clean))
      {{ev, cols}, codes}
    end
  end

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

  defp geo_columns(%{"$geoip_disable" => true}, _ip, _db), do: %{}
  defp geo_columns(_props, nil, _db), do: %{}
  defp geo_columns(_props, ip, nil), do: ip |> Geo.lookup() |> Map.take(@geo_fields)
  defp geo_columns(_props, ip, db), do: ip |> Geo.lookup(db) |> Map.take(@geo_fields)

  defp ua_columns(%{"$os" => _}, _ua), do: %{}
  defp ua_columns(_props, nil), do: %{}
  defp ua_columns(_props, ua), do: ua |> UA.parse() |> Map.take(@ua_fields)

  # -- URL, UTM and referrer (§3.6)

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

  # shortcut: governance (02 §6.5 step 8, §13: blocked_events, pii_props hash|drop, allowlists) needs env snapshot
  # fields that do not exist yet; they apply here
  defp governance(props, _cfg), do: props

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
