defmodule Ket.Ingest.Jobs.RefreshGeoIPTest do
  # changes the :ket :ingest env, hence async: false; nothing here reaches the network
  use ExUnit.Case, async: false

  alias Ket.Ingest.Jobs.RefreshGeoIP

  @fixture Path.expand("../../../fixtures/geoip/GeoLite2-ASN-Test.mmdb", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "ket_geoip_#{System.unique_integer([:positive])}")
    env = Application.get_env(:ket, :ingest, [])

    on_exit(fn ->
      Application.put_env(:ket, :ingest, env)
      File.rm_rf!(dir)
    end)

    %{dir: dir, env: env}
  end

  test "install unpacks an mmdb atomically and refuses anything else", %{dir: dir} do
    path = Path.join([dir, "sub", "asn.mmdb"])
    mmdb = File.read!(@fixture)

    assert RefreshGeoIP.install(path, :zlib.gzip(mmdb)) == :ok
    assert File.read!(path) == mmdb
    refute File.exists?(path <> ".tmp")

    assert RefreshGeoIP.install(path, "not gzip") == {:error, :bad_archive}
    assert RefreshGeoIP.install(path, :zlib.gzip("<html>not found</html>")) == {:error, :not_mmdb}
    assert File.read!(path) == mmdb
  end

  test "stale? and urls", %{dir: dir} do
    path = Path.join(dir, "f.mmdb")
    assert RefreshGeoIP.stale?(path)
    File.mkdir_p!(dir)
    File.write!(path, "x")
    refute RefreshGeoIP.stale?(path)
    assert RefreshGeoIP.stale?(path, System.os_time(:second) + 26 * 86_400)

    assert RefreshGeoIP.urls("dbip-city-lite", ~D[2026-01-15]) == [
             "https://download.db-ip.com/free/dbip-city-lite-2026-01.mmdb.gz",
             "https://download.db-ip.com/free/dbip-city-lite-2025-12.mmdb.gz"
           ]
  end

  test "perform skips when auto-update is off or the paths are custom", %{dir: dir, env: env} do
    Application.put_env(:ket, :ingest, Keyword.put(env, :geoip_auto_update, false))
    assert RefreshGeoIP.perform(%Oban.Job{}) == :ok

    custom = [
      geoip_auto_update: true,
      geoip_db: Path.join(dir, "c.mmdb"),
      geoip_asn_db: Path.join(dir, "a.mmdb")
    ]

    Application.put_env(:ket, :ingest, Keyword.merge(env, custom))
    assert RefreshGeoIP.perform(%Oban.Job{}) == :ok
    refute File.exists?(dir)
  end

  test "the job is in the app's crontab" do
    assert {"17 4 * * *", RefreshGeoIP} in Keyword.fetch!(Ket.Ingest.jobs(), :crontab)
  end
end
