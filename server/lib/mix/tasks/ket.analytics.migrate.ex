defmodule Mix.Tasks.Ket.Analytics.Migrate do
  @shortdoc "Applies pending analytics database migrations"
  @moduledoc """
  Applies pending migrations of the analytics database (`KET_ANALYTICS_DB`, default `clickhouse`, 11 §6.2).

      mix ket.analytics.migrate [--database ket] [--cluster NAME]

  ClickHouse: connects to `KET_CH_URL` (default `http://ket:ket@127.0.0.1:18123`, with `KET_CH_USER` /
  `KET_CH_PASSWORD` overriding its userinfo, as for the server); the URL path is the database unless
  `--database` is given (default `ket`). Other backends migrate what their boot config names.
  `mix ket.ch.migrate` is the old name, kept for one release.
  """
  use Mix.Task
  use Boundary, classify_to: Ket.Analytics

  alias Ket.Analytics.CH.Migrator

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [database: :string, cluster: :string])
    config = config(System.get_env())

    applied =
      case config[:analytics_db] do
        :clickhouse -> clickhouse(config, opts)
        _ -> Ket.Analytics.migrate(config)
      end

    Mix.shell().info("applied #{length(applied)} #{config[:analytics_db]} migration(s)")
  end

  defp clickhouse(config, opts) do
    {:ok, _} = Application.ensure_all_started(:ch)
    {conn_opts, url_db, cluster} = ch_opts(config)
    {:ok, conn} = Ch.start_link(conn_opts)

    Migrator.run(conn,
      database: opts[:database] || url_db || "ket",
      cluster: opts[:cluster] || cluster
    )
  end

  @doc false
  # {Ch connection opts, database from the URL path or nil, KET_CH_CLUSTER}, parsed by Ket.Config like the server
  def conn_opts(env), do: env |> config() |> ch_opts()

  defp config(env) do
    case Ket.Config.from_env(Map.put_new(env, "KET_CH_URL", "http://ket:ket@127.0.0.1:18123")) do
      {:ok, config} -> config
      {:error, msg} -> Mix.raise(msg)
    end
  end

  defp ch_opts(config) do
    url = config[:ch_url]
    opts = Ket.CH.conn_opts(url)
    db = if String.trim_leading(URI.parse(url).path || "", "/") != "", do: opts[:database]
    {Keyword.delete(opts, :database), db, config[:ch_cluster]}
  end
end
