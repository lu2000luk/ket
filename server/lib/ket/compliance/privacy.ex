defmodule Ket.Compliance.Privacy do
  @moduledoc """
  IP, geo and user-agent handling of an environment (06 §5.4.1), the `:privacy` part of the ingest snapshot
  (`Ket.Ingest.EnvConfig`):

    * `ip_mode`: `drop` (default: GeoIP lookup, then discard), `truncate` (IPv4 /24, IPv6 /48, stored), `full`
      (stored; the `privacy_settings.update` Op needs `compliance:admin`, a human confirmation and is audited);
    * `geo_precision`: `city` (default) | `region` | `country` | `none` (no GeoIP columns at all);
    * `ua_mode`: `parsed` (default: browser/os/device columns, the raw UA string dropped) | `full` (the raw string
      also stays in `properties.$user_agent`).

  Storage: `ip_mode` is the env's `settings["store_ip"]` (`none` / `truncated` / `full`, the key the older
  `ingest.update_settings` Op writes too, so both Ops agree); the others live in `settings["privacy"]`.
  """

  @ip_modes %{"drop" => "none", "truncate" => "truncated", "full" => "full"}
  @geo ~w(city region country none)
  @ua ~w(parsed full)

  @type t :: %{
          ip_mode: :drop | :truncate | :full,
          geo_precision: :city | :region | :country | :none,
          ua_mode: :parsed | :full
        }

  @doc "The accepted values per setting."
  def ip_modes, do: Map.keys(@ip_modes)
  def geo_precisions, do: @geo
  def ua_modes, do: @ua

  @doc "The settings of a `settings` map (defaults filled in)."
  @spec from_settings(map() | nil) :: t()
  def from_settings(settings) do
    v = view(settings)

    %{
      ip_mode:
        Map.fetch!(%{"drop" => :drop, "truncate" => :truncate, "full" => :full}, v["ip_mode"]),
      geo_precision:
        Map.fetch!(
          %{"city" => :city, "region" => :region, "country" => :country, "none" => :none},
          v["geo_precision"]
        ),
      ua_mode: if(v["ua_mode"] == "full", do: :full, else: :parsed)
    }
  end

  @doc "The settings as the Ops show them (string values)."
  @spec view(map() | nil) :: map()
  def view(settings) do
    s = settings || %{}
    p = if is_map(s["privacy"]), do: s["privacy"], else: %{}

    %{
      "ip_mode" =>
        Enum.find_value(@ip_modes, "drop", fn {m, stored} -> if s["store_ip"] == stored, do: m end),
      "geo_precision" => if(p["geo_precision"] in @geo, do: p["geo_precision"], else: "city"),
      "ua_mode" => if(p["ua_mode"] in @ua, do: p["ua_mode"], else: "parsed")
    }
  end

  @doc "`settings` with the given string-keyed changes (`ip_mode`, `geo_precision`, `ua_mode`) applied."
  @spec put(map() | nil, map()) :: map()
  def put(settings, changes) do
    s = settings || %{}
    p = if is_map(s["privacy"]), do: s["privacy"], else: %{}
    s = if m = changes["ip_mode"], do: Map.put(s, "store_ip", Map.fetch!(@ip_modes, m)), else: s
    p = Map.merge(p, Map.take(changes, ~w(geo_precision ua_mode)))
    Map.put(s, "privacy", p)
  end

  @doc "The `ingest` form of `ip_mode` (`Ket.Ingest.Enrich` stores per it)."
  @spec store_ip(t()) :: :none | :truncated | :full
  def store_ip(%{ip_mode: :drop}), do: :none
  def store_ip(%{ip_mode: :truncate}), do: :truncated
  def store_ip(%{ip_mode: :full}), do: :full

  @doc "GeoIP columns cut to the precision (`:country_code`, `:region`, `:city`)."
  @spec geo(map(), t() | atom()) :: map()
  def geo(cols, %{geo_precision: p}), do: geo(cols, p)
  def geo(cols, :city), do: cols
  def geo(cols, :region), do: Map.delete(cols, :city)
  def geo(cols, :country), do: Map.drop(cols, [:region, :city])
  def geo(_cols, :none), do: %{}
end
