defmodule Ket.Ingest.Geo do
  @moduledoc """
  GeoIP for enrichment (02 §3.4, OD-35): `locus` loaders hold the City and ASN mmdb files in memory (edge role, 02
  §6.1) and reload them when the file changes (checked every 30 s), so `Ket.Ingest.Jobs.RefreshGeoIP` or an operator
  replacing the file needs no restart.

  Files: `KET_GEOIP_DB` (DB-IP City Lite by default, or a MaxMind GeoLite2/GeoIP2 City mmdb) and `KET_GEOIP_ASN_DB`
  (DB-IP ASN Lite or GeoLite2 ASN, for the datacenter bot signal in `Ket.Ingest.Bots`). A missing file is not an
  error: lookups return nils until it appears.

  Output keys match the `events` columns `country_code` (ISO 3166-1 alpha-2), `region` (first subdivision's English
  name) and `city` (English name). IPv4-mapped IPv6 addresses are looked up as IPv4; private and reserved addresses
  are not in the databases, so they return nils.

  shortcut: the refresh job writes the files on the jobs node; edge nodes on other hosts need a shared geoip
  directory or mounted files, until edges refresh themselves.
  """

  import Bitwise

  @city :ket_geo_city
  @asn :ket_geo_asn
  @default_paths [
    city: "/var/lib/ket/geoip/dbip-city-lite.mmdb",
    asn: "/var/lib/ket/geoip/dbip-asn-lite.mmdb"
  ]
  @empty %{country_code: nil, region: nil, city: nil}

  @type result :: %{
          country_code: String.t() | nil,
          region: String.t() | nil,
          city: String.t() | nil
        }

  @doc "The loader children for the edge role."
  def children do
    for {kind, id} <- [city: @city, asn: @asn],
        do: :locus.loader_child_spec(id, path(kind), [])
  end

  @doc "The configured mmdb path of `:city` or `:asn`."
  def path(kind), do: config(kind) || Keyword.fetch!(@default_paths, kind)

  @doc "True when `kind` uses the default (auto-updated) path: the image's, or the same file under `KET_DATA_DIR`."
  def default_path?(kind) do
    default = Keyword.fetch!(@default_paths, kind)
    dir = Application.get_env(:ket, :boot, [])[:data_dir]
    path(kind) in [default, dir && Path.join([dir, "geoip", Path.basename(default)])]
  end

  defp config(:city), do: Application.get_env(:ket, :ingest, [])[:geoip_db]
  defp config(:asn), do: Application.get_env(:ket, :ingest, [])[:geoip_asn_db]

  @doc "Country, region and city of `ip`; all nil when unknown or no database is loaded. Never raises."
  @spec lookup(:inet.ip_address() | term(), atom()) :: result()
  def lookup(ip, db \\ @city) do
    case find(db, ip) do
      %{} = entry ->
        %{
          country_code: str(get_in(entry, ["country", "iso_code"])),
          region: region(entry["subdivisions"]),
          city: str(get_in(entry, ["city", "names", "en"]))
        }

      nil ->
        @empty
    end
  end

  @doc """
  The consent region (`Ket.Ingest.Region`) of a client IP string: `"CC-SUB"` (ISO 3166-2 code of the first
  subdivision) or `"CC"`, nil when unknown or no database is loaded. Never raises.
  """
  @spec consent_region(String.t() | term(), atom()) :: String.t() | nil
  def consent_region(ip, db \\ @city) do
    with true <- is_binary(ip),
         {:ok, addr} <- :inet.parse_address(String.to_charlist(ip)),
         %{} = entry <- find(db, addr),
         cc when is_binary(cc) <- str(get_in(entry, ["country", "iso_code"])) do
      case entry["subdivisions"] do
        [%{"iso_code" => sub} | _] when is_binary(sub) and sub != "" -> "#{cc}-#{sub}"
        _ -> cc
      end
    else
      _ -> nil
    end
  end

  @doc "The autonomous system number of `ip`, or nil. Never raises."
  @spec asn(:inet.ip_address() | term(), atom()) :: non_neg_integer() | nil
  def asn(ip, db \\ @asn) do
    case find(db, ip) do
      %{"autonomous_system_number" => n} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp find(db, ip) when is_tuple(ip) do
    case :locus.lookup(db, v4(ip)) do
      {:ok, %{} = entry} -> entry
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp find(_db, _ip), do: nil

  defp v4({0, 0, 0, 0, 0, 0xFFFF, a, b}), do: {a >>> 8, a &&& 255, b >>> 8, b &&& 255}
  defp v4(ip), do: ip

  defp region([%{} = first | _]), do: str(get_in(first, ["names", "en"]))
  defp region(_), do: nil

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_v), do: nil
end
