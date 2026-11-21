defmodule Ket.Ingest.Jobs.RefreshGeoIP do
  @moduledoc """
  Keeps the DB-IP City Lite and ASN Lite files current (02 §3.4) when `KET_GEOIP_AUTO_UPDATE=true` (the default).

  Runs daily and downloads a file only when it is missing or older than 25 days, so a fresh install gets its
  databases within a day and the refresh is monthly (DB-IP publishes monthly; the previous month is tried while the
  current one is not out yet). Only files at the default paths are touched: a custom `KET_GEOIP_DB` /
  `KET_GEOIP_ASN_DB` (e.g. MaxMind) is never overwritten. Downloads go through `Ket.Egress`; the file is replaced
  atomically and `Ket.Ingest.Geo`'s loaders pick it up on their next check. Air-gapped installs set the var to
  `false` and mount the files.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.Ingest.Geo

  @max_age_s 25 * 86_400
  # the City Lite archive is ~130 MB; a larger body is refused, not truncated into a broken file
  @max_download 512 * 1024 * 1024
  @mmdb_marker <<0xAB, 0xCD, 0xEF, "MaxMind.com">>
  @editions [city: "dbip-city-lite", asn: "dbip-asn-lite"]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"17 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    if Keyword.get(Application.get_env(:ket, :ingest, []), :geoip_auto_update, true),
      do: Enum.find_value(@editions, :ok, fn {kind, edition} -> refresh_due(kind, edition) end),
      else: :ok
  end

  # nil when done or not due, else the error (Oban retries the job)
  defp refresh_due(kind, edition) do
    path = Geo.path(kind)
    result = if Geo.default_path?(kind) and stale?(path), do: refresh(edition, path), else: :ok
    if result != :ok, do: result
  end

  @doc "True when `path` is missing or older than 25 days."
  def stale?(path, now \\ System.os_time(:second)) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> now - mtime > @max_age_s
      {:error, _} -> true
    end
  end

  @doc "Download URLs for `edition`, current month first (`today` in UTC)."
  def urls(edition, today \\ Date.utc_today()) do
    previous = today |> Date.beginning_of_month() |> Date.add(-1)

    for d <- [today, previous],
        do: "https://download.db-ip.com/free/#{edition}-#{Calendar.strftime(d, "%Y-%m")}.mmdb.gz"
  end

  defp refresh(edition, path) do
    Enum.reduce_while(urls(edition), {:error, :not_found}, fn url, acc ->
      case Ket.Egress.request("GET", url, [], "", timeout: 600_000, max_body: @max_download + 1) do
        {:ok, %{status: 200, body: gz}} when byte_size(gz) <= @max_download ->
          {:halt, install(path, gz)}

        {:ok, %{status: 404}} ->
          {:cont, acc}

        {:ok, %{status: status}} ->
          {:halt, {:error, {:http_status, status}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  @doc "Unpacks a gzipped mmdb and replaces `path` atomically; refuses anything that is not an mmdb."
  @spec install(Path.t(), binary()) :: :ok | {:error, term()}
  # sobelow_skip ["Traversal.FileModule"]
  # the path is operator config (Geo.path/1), never request data
  def install(path, gz) do
    with {:ok, mmdb} <- gunzip(gz),
         true <- :binary.match(mmdb, @mmdb_marker) != :nomatch || {:error, :not_mmdb},
         tmp = path <> ".tmp",
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, mmdb) do
      File.rename(tmp, path)
    end
  end

  # sobelow_skip ["DOS.Decompression"]
  # a DB-IP archive from the operator-enabled refresh, capped at @max_download compressed
  defp gunzip(gz) do
    {:ok, :zlib.gunzip(gz)}
  rescue
    ErlangError -> {:error, :bad_archive}
  end
end
