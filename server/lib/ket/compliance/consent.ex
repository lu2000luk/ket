defmodule Ket.Compliance.Consent do
  @moduledoc """
  Server-side consent enforcement at the edge, before the WAL (06 §5.3.3). The SDK is never trusted to have behaved.

  Consent bits (06 §5.3.1, 02 §4.7, per event): bit0 analytics, bit1 marketing, bit2 personalization, bit3 replay,
  bit4 ai_logging, bit14 PRESENT (the SDK recorded a state), bit15 cookieless.

  The env config lives in `environments.settings["consent"]` (`mode`, `region_map` overrides, `enforcement`), read
  through a per-node cache (10 s TTL, cleared at once on `consent_configs.update` by a PubSub message). Modes:
  `opt_in`, `opt_out`, `cookieless` and `auto` (the default, OD-20): the mode of the client's region (`region_mode/2`;
  EEA, CH, GB and BR `opt_in`, everything else `opt_out`, OD-21; no region maps to `cookieless` by default). An
  unknown region gets the strictest mode, `opt_in`.

  Per event (`enforce/3`), under `enforcement: :strict` (`:trust_sdk` passes events through untouched):
  1. No PRESENT bit: the purposes come from the mode (opt_in nothing, opt_out all, cookieless analytics and
     ai_logging). Cookieless (bit15 or mode) never grants marketing, personalization or replay; a `Sec-GPC: 1`
     request denies marketing. The stored `consent` is the enforced bits plus the sent PRESENT/cookieless flags.
  2. `$consent` (the proof record, `necessary`) is always kept as sent. Without `analytics` every other event is
     dropped (`$flag_exposure` included: its aggregate counters are not built yet), counted as `consent_dropped`.
  3. `marketing` denied: `utm_*` and click-id properties (06 §5.3.3 plus the 02 §3.6 click ids, `$initial_` forms too)
     are removed from properties, `set` and `set_once`, the marketing params from `$current_url`, the query string
     from `$referrer`; `set` gets `$marketing_opt_out: true` (the profile flag Messaging/Pipelines honor).
  4. Cookieless: `anonymous_id` becomes the daily `Ket.Compliance.Cookieless` id, `app_user_id` and the `$device_id`
     property are removed. No salt (app DB down): the event is dropped as `cookieless_unavailable`.

  Crash and feedback items (strip identifiers instead of dropping) and `ai_logging` (the AI proxy) apply these bits
  on their own paths.
  """
  import Bitwise
  require Logger

  alias Ket.Compliance.Cookieless

  @analytics 0x0001
  @marketing 0x0002
  @personalization 0x0004
  @replay 0x0008
  @ai_logging 0x0010
  @purposes 0x001F
  @present 0x4000
  @cookieless 0x8000

  @modes %{"opt_in" => :opt_in, "opt_out" => :opt_out, "cookieless" => :cookieless}
  @eea ~w(AT BE BG HR CY CZ DK EE FI FR DE GR HU IE IT LV LT LU MT NL PL PT RO SK SI ES SE IS LI NO)
  @default_region_map (@eea ++ ~w(CH GB BR))
                      |> Map.new(&{&1, :opt_in})
                      |> Map.put("*", :opt_out)
  @click_ids ~w(gclid gbraid wbraid fbclid msclkid ttclid li_fat_id twclid)

  @table :ket_consent_configs
  @ttl_ms 10_000
  @topic "compliance:consent"

  @type mode :: :opt_in | :opt_out | :cookieless
  @type config :: %{
          mode: mode() | :auto,
          region_map: %{String.t() => mode()},
          enforcement: :strict | :trust_sdk
        }
  @typedoc """
  The request facts: `region` from `Ket.Ingest.Region` (nil: unknown), `key_kind` `:pk | :sk`, `gpc` the
  `Sec-GPC: 1` header, `ip` and `user_agent` for cookieless ids.
  """
  @type meta :: %{
          required(:env_id) => String.t(),
          required(:key_kind) => atom(),
          optional(:region) => String.t() | nil,
          optional(:gpc) => boolean(),
          optional(:ip) => String.t(),
          optional(:user_agent) => String.t() | nil
        }

  @doc "Mode names a stored config or a `region_map` value may use (`auto` only as the env mode)."
  def modes, do: Map.keys(@modes)

  def default_region_map, do: @default_region_map

  @doc "The config of an env without one: `auto`, the default region map, strict."
  @spec default() :: config()
  def default, do: %{mode: :auto, region_map: @default_region_map, enforcement: :strict}

  @doc "The config stored in an env's `settings` (unknown values fall back to the defaults)."
  @spec from_settings(map() | nil) :: config()
  def from_settings(settings) do
    c = stored(settings)
    overrides = for {k, v} <- c["region_map"] || %{}, m = @modes[v], into: %{}, do: {k, m}

    %{
      mode: Map.get(@modes, c["mode"], :auto),
      region_map: Map.merge(@default_region_map, overrides),
      enforcement: if(c["enforcement"] == "trust_sdk", do: :trust_sdk, else: :strict)
    }
  end

  @doc "The raw `settings[\"consent\"]` map (`%{}` when unset)."
  @spec stored(map() | nil) :: map()
  def stored(%{"consent" => %{} = c}), do: c
  def stored(_), do: %{}

  @doc "The mode that applies to a request: `auto` by region; `ket_sk_` traffic under `auto` is `opt_out`."
  @spec mode(config(), meta()) :: mode()
  # shortcut: a server key's IP is the customer backend, not the user, so no region applies; the user's last recorded
  # consent from the profile cache (06 §5.3.3) replaces this once profiles exist
  def mode(%{mode: :auto}, %{key_kind: :sk}), do: :opt_out
  def mode(%{mode: :auto, region_map: map}, meta), do: region_mode(map, meta[:region])
  def mode(%{mode: mode}, _meta), do: mode

  @doc ~s[The mode of a region (`"DE"`, `"US-CA"`): exact code, then its country, then `"*"`; unknown is `opt_in`.]
  @spec region_mode(map(), String.t() | nil) :: mode()
  def region_mode(_map, nil), do: :opt_in

  def region_mode(map, region) do
    [country | _] = String.split(region, "-", parts: 2)
    map[region] || map[country] || map["*"] || :opt_in
  end

  @doc """
  Enforces consent on normalized events (`Ket.Ingest.JSON` tuples). Returns the kept events in order and the
  warning counts (`consent_dropped`, `cookieless_unavailable`). Never fails.
  """
  @spec enforce([tuple()], config(), meta()) :: {[tuple()], %{atom() => pos_integer()}}
  def enforce(events, %{enforcement: :trust_sdk}, _meta), do: {events, %{}}

  def enforce(events, config, meta) do
    mode = mode(config, meta)

    {kept, warnings} =
      Enum.reduce(events, {[], %{}}, fn ev, {kept, ws} ->
        case event(ev, mode, meta) do
          {:drop, code} -> {kept, Map.update(ws, code, 1, &(&1 + 1))}
          ev -> {[ev | kept], ws}
        end
      end)

    if n = warnings[:consent_dropped] do
      :telemetry.execute([:ket, :compliance, :consent, :dropped], %{count: n}, %{
        purpose: :analytics
      })
    end

    {Enum.reverse(kept), warnings}
  end

  defp event(ev, mode, meta) do
    sent = elem(ev, 6)
    cookieless = band(sent, @cookieless) != 0 or mode == :cookieless
    bits = if band(sent, @present) != 0, do: band(sent, @purposes), else: derived(mode)

    bits =
      if cookieless,
        do: band(bits, bnot(@marketing ||| @personalization ||| @replay)),
        else: bits

    bits = if meta[:gpc] == true, do: band(bits, bnot(@marketing)), else: bits
    flags = band(sent, @present) ||| if(cookieless, do: @cookieless, else: 0)

    cond do
      elem(ev, 0) == "$consent" ->
        ev

      band(bits, @analytics) == 0 ->
        {:drop, :consent_dropped}

      true ->
        ev
        |> put_elem(6, bits ||| flags)
        |> rewrite(band(bits, @marketing) != 0, cookieless, meta)
    end
  end

  defp derived(:opt_in), do: 0
  defp derived(:opt_out), do: @purposes
  defp derived(:cookieless), do: @analytics ||| @ai_logging

  # marketing granted and not cookieless: nothing to rewrite
  defp rewrite(ev, true, false, _meta), do: ev

  defp rewrite(ev, marketing, cookieless, meta) do
    props = decode(elem(ev, 8))

    {props, ev} =
      if marketing, do: {props, ev}, else: {strip(props), strip_person(ev, cookieless)}

    if cookieless do
      host = props["$host"] || url_host(props["$current_url"]) || ""

      case Cookieless.anonymous_id(meta.env_id, meta[:ip] || "", meta[:user_agent] || "", host) do
        {:ok, id} ->
          ev
          |> put_elem(2, id)
          |> put_elem(3, nil)
          |> put_elem(13, false)
          |> put_elem(8, encode(Map.delete(props, "$device_id")))

        :error ->
          {:drop, :cookieless_unavailable}
      end
    else
      put_elem(ev, 8, encode(props))
    end
  end

  # a daily cookieless id is no person worth flagging
  defp strip_person(ev, cookieless) do
    set = strip(decode(elem(ev, 9)))
    set = if cookieless, do: set, else: Map.put(set, "$marketing_opt_out", true)
    set_json = if set == %{} and elem(ev, 9) == nil, do: nil, else: encode(set)
    once = elem(ev, 10) && encode(strip(decode(elem(ev, 10))))
    ev |> put_elem(9, set_json) |> put_elem(10, once)
  end

  defp strip(map) do
    for {k, v} <- map, not marketing_key?(k), into: %{} do
      cond do
        k in ~w($referrer $initial_referrer) and is_binary(v) ->
          {k, v |> String.split("?", parts: 2) |> hd()}

        k in ~w($current_url $initial_current_url) and is_binary(v) ->
          {k, strip_url(v)}

        true ->
          {k, v}
      end
    end
  end

  defp marketing_key?(k) do
    base = k |> String.trim_leading("$") |> String.replace_prefix("initial_", "")
    marketing_param?(base)
  end

  defp marketing_param?(name) do
    name = String.downcase(name)
    String.starts_with?(name, "utm_") or name in @click_ids
  end

  defp strip_url(url) do
    case String.split(url, "?", parts: 2) do
      [base, rest] ->
        {query, frag} =
          case String.split(rest, "#", parts: 2) do
            [q, f] -> {q, "#" <> f}
            [q] -> {q, ""}
          end

        kept =
          query
          |> String.split("&")
          |> Enum.reject(&(&1 |> String.split("=", parts: 2) |> hd() |> marketing_param?()))

        base <> if(kept == [], do: "", else: "?" <> Enum.join(kept, "&")) <> frag

      [_] ->
        url
    end
  end

  defp url_host(url) when is_binary(url), do: URI.parse(url).host
  defp url_host(_), do: nil

  defp decode(nil), do: %{}

  defp decode(json) do
    case :json.decode(json) do
      %{} = m -> m
      _ -> %{}
    end
  end

  defp encode(v), do: v |> :json.encode() |> IO.iodata_to_binary()

  # -- per-node config cache

  @doc "The PubSub topic of config changes (`{:consent_config, env_id}`)."
  def topic, do: @topic

  @doc false
  def create,
    do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc "The env's config, cached per node for 10 s. App DB unreachable: `opt_in` (fail closed), not cached."
  @spec config(String.t()) :: config()
  def config(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {c, expires} when expires > now -> c
      _ -> load(env_id, now)
    end
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, c, expires}] -> {c, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    c =
      case Ket.Tenancy.get_environment(env_id) do
        nil -> default()
        env -> from_settings(env.settings)
      end

    try do
      :ets.insert(@table, {env_id, c, now + @ttl_ms})
    rescue
      ArgumentError -> :ok
    end

    c
  rescue
    e ->
      Logger.warning("consent config of #{env_id} unavailable: #{Exception.message(e)}")
      %{default() | mode: :opt_in}
  end

  @doc "Drops the cached config of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears `env_id`'s cached config on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:consent_config, env_id})
    end)
  end
end
