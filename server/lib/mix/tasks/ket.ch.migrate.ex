defmodule Mix.Tasks.Ket.Ch.Migrate do
  @shortdoc "Applies pending ClickHouse migrations"
  @moduledoc """
  Applies pending ClickHouse migrations.

      mix ket.ch.migrate [--database ket] [--cluster NAME]

  Connects to `KET_CH_URL` (default `http://ket:ket@127.0.0.1:18123`); the URL path is the
  database unless `--database` is given (default `ket`).
  """
  use Mix.Task
  use Boundary, classify_to: Ket.CH

  alias Ket.CH.Migrator

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [database: :string, cluster: :string])
    {:ok, _} = Application.ensure_all_started(:ch)

    {conn_opts, url_db} =
      conn_opts(System.get_env("KET_CH_URL", "http://ket:ket@127.0.0.1:18123"))

    {:ok, conn} = Ch.start_link(conn_opts)

    applied =
      Migrator.run(conn, database: opts[:database] || url_db || "ket", cluster: opts[:cluster])

    Mix.shell().info("applied #{length(applied)} ClickHouse migration(s)")
  end

  @doc false
  # {Ch connection opts, database from the URL path or nil}
  def conn_opts(url) do
    uri = URI.parse(url)
    [user, pass] = (uri.userinfo || "default") |> String.split(":", parts: 2) |> pad()

    db =
      case String.trim_leading(uri.path || "", "/") do
        "" -> nil
        path -> URI.decode(path)
      end

    {[
       scheme: uri.scheme,
       hostname: uri.host,
       port: uri.port,
       username: URI.decode(user),
       password: URI.decode(pass)
     ], db}
  end

  defp pad([user]), do: [user, ""]
  defp pad(pair), do: pair
end
