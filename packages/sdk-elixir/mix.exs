defmodule KetSdk.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :ket_sdk,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      start_permanent: Mix.env() == :prod,
      deps: [
        {:plug, "1.20.4", optional: true},
        {:opentelemetry_api, "1.5.0", optional: true},
        {:opentelemetry, "1.7.0", optional: true},
        {:opentelemetry_exporter, "1.11.0", optional: true}
      ],
      description: "Ket server SDK for Elixir: KPK events, user tokens, local flag evaluation",
      package: [licenses: ["AGPL-3.0-only"]]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :inets, :ssl, :public_key]]
end
