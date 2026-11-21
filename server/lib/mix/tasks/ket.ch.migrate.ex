defmodule Mix.Tasks.Ket.Ch.Migrate do
  @shortdoc "Applies pending ClickHouse migrations"
  @moduledoc """
  Applies pending ClickHouse migrations.

      mix ket.ch.migrate [--database ket] [--cluster NAME]

  Connects to `KET_CH_URL` (default `http://ket:ket@127.0.0.1:18123`, with `KET_CH_USER` /
  `KET_CH_PASSWORD` overriding its userinfo, as for the server); the URL path is the
  database unless `--database` is given (default `ket`).
  """
  use Mix.Task
  use Boundary, classify_to: Ket.CH

  alias Ket.CH.Migrator

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [database: :string, cluster: :string])
    {:ok, _} = Application.ensure_all_started(:ch)

    {conn_opts, url_db, cluster} = conn_opts(System.get_env())
    {:ok, conn} = Ch.start_link(conn_opts)

    applied =
      Migrator.run(conn,
        database: opts[:database] || url_db || "ket",
        cluster: opts[:cluster] || cluster
      )

    Mix.shell().info("applied #{length(applied)} ClickHouse migration(s)")
  end

  @doc false
  # {Ch connection opts, database from the URL path or nil, KET_CH_CLUSTER}, parsed by Ket.Config like the server
  def conn_opts(env) do
    env = Map.put_new(env, "KET_CH_URL", "http://ket:ket@127.0.0.1:18123")

    config =
      case Ket.Config.from_env(env) do
        {:ok, config} -> config
        {:error, msg} -> Mix.raise(msg)
      end

    url = config[:ch_url]
    opts = Ket.CH.conn_opts(url)
    db = if String.trim_leading(URI.parse(url).path || "", "/") != "", do: opts[:database]
    {Keyword.delete(opts, :database), db, config[:ch_cluster]}
  end
end
