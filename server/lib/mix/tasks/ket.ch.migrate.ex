defmodule Mix.Tasks.Ket.Ch.Migrate do
  @shortdoc "Applies pending ClickHouse migrations"
  @moduledoc """
  Applies pending ClickHouse migrations.

      mix ket.ch.migrate [--database ket] [--cluster NAME]

  Connects to `KET_CH_URL` (default `http://ket:ket@127.0.0.1:18123`).
  """
  use Mix.Task
  use Boundary, classify_to: Ket.CH

  alias Ket.CH.Migrator

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [database: :string, cluster: :string])
    {:ok, _} = Application.ensure_all_started(:ch)
    uri = URI.parse(System.get_env("KET_CH_URL", "http://ket:ket@127.0.0.1:18123"))
    [user, pass] = String.split(uri.userinfo || "default:", ":", parts: 2)

    {:ok, conn} =
      Ch.start_link(
        scheme: uri.scheme,
        hostname: uri.host,
        port: uri.port,
        username: user,
        password: pass
      )

    applied = Migrator.run(conn, database: opts[:database] || "ket", cluster: opts[:cluster])

    Mix.shell().info("applied #{length(applied)} ClickHouse migration(s)")
  end
end
