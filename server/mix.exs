defmodule Ket.MixProject do
  use Mix.Project

  def project do
    [
      app: :ket,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:boundary] ++ Mix.compilers(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # overlays: bin/ket-entry, the image entrypoint that runs any `ket` command (11 §9.2)
      releases: [
        ket: [include_executables_for: [:unix], overlays: ["rel/overlays"], steps: [:assemble]]
      ]
    ]
  end

  # mix ket.golden.update runs the golden tests (11 §8)
  def cli, do: [preferred_envs: ["ket.agent_eval": :test, "ket.golden.update": :test]]

  def application do
    [
      mod: {Ket.Application, []},
      extra_applications: [:logger, :os_mon]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # web
      {:phoenix, "~> 1.8.17"},
      {:bandit, "~> 1.15.0"},
      {:open_api_spex, "~> 3.22.4"},
      # http client
      {:finch, "~> 0.25.0"},
      # the AI relay and Ket.Egress speak HTTP/1.1 on Mint directly (04 §3.3); already locked through finch
      {:mint, "~> 1.11.0"},
      # realtime WebSocket passthrough to the provider (04 §25.7): the upstream client on the same Mint connection
      {:mint_web_socket, "~> 1.0.6"},
      # app db (§5)
      {:ecto_sql, "~> 3.14.0"},
      {:postgrex, "~> 0.22.4"},
      # app-DB connectors (03 §12): Redis / Valkey
      {:redix, "~> 1.10.0"},
      # app-DB connectors (03 §12): MySQL / MariaDB, MongoDB
      {:myxql, "~> 0.9.0"},
      {:mongodb_driver, "~> 1.6.4"},
      {:ecto_libsql, "~> 0.9.1"},
      # clickhouse (§6)
      {:ch, "~> 0.9.3"},
      # embedded DuckDB analytics backend (11 §7.2, R-25): bundles DuckDB 2.0.1, MIT
      {:duckdbex, "~> 0.7.1"},
      # jobs, cluster, cache, processes
      {:oban, "~> 2.24.2"},
      {:libcluster, "~> 3.6.0"},
      {:cachex, "~> 4.1.1"},
      {:muontrap, "~> 2.0.1"},
      # IANA time zones for script cron schedules (03 §6.2); the data ships in the package, no runtime download
      {:tz, "~> 0.28.4"},
      # ingest enrichment (02 §3.4, §3.5): in-memory mmdb reader, UA parser over Matomo device-detector data
      {:locus, "~> 2.3.17"},
      {:ua_inspector, "~> 3.12.0"},
      # ua_inspector pins hackney 1.x for its database downloader, which Ket never runs; 4.x has the advisory fixes
      {:hackney, "~> 4.11.1", override: true},
      # config, auth
      {:nimble_options, "~> 1.2.0"},
      {:argon2_elixir, "~> 4.1.3"},
      # native (ket_wire NIF); ecto_libsql's optional rustler requirement caps this at 0.37.x
      {:rustler, "~> 0.37.3", runtime: false},
      # observability (§12)
      {:telemetry, "~> 1.4.3"},
      {:telemetry_metrics, "~> 1.2.0"},
      {:telemetry_poller, "~> 1.3.0"},
      # Prometheus exposition on the admin port (08 §8.1)
      {:peep, "~> 5.0.1"},
      {:logger_json, "~> 7.0.4"},
      {:opentelemetry, "~> 1.7.0"},
      {:opentelemetry_api, "~> 1.5.0"},
      {:opentelemetry_exporter, "~> 1.11.0"},
      {:opentelemetry_phoenix, "~> 2.0.1"},
      {:opentelemetry_bandit, "~> 0.3.0"},
      {:opentelemetry_ecto, "~> 1.2.0"},
      {:opentelemetry_oban, "~> 1.2.0"},
      # build-time checks
      {:boundary, "~> 0.12.0", runtime: false},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19.0", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1.5", only: [:dev, :test], runtime: false},
      {:benchee, "~> 1.5.1", only: [:dev, :test]},
      {:stream_data, "~> 1.4.0", only: [:dev, :test]},
      # the agent eval cases (07 §6, bench/agent-evals/cases/*.yaml); already locked through mix_audit
      {:yaml_elixir, "~> 2.12.2", only: [:dev, :test]}
    ]
  end
end
