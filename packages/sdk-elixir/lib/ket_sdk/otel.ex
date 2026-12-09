defmodule KetSdk.OTel do
  @moduledoc """
  One-call OpenTelemetry for Elixir services sending to Ket (plan 21 §6.4). Add the optional dependencies
  `{:opentelemetry, "~> 1.7"}`, `{:opentelemetry_api, "~> 1.5"}` and `{:opentelemetry_exporter, "~> 1.11"}`
  (and any of `opentelemetry_phoenix`, `opentelemetry_bandit`, `opentelemetry_ecto`, `opentelemetry_finch`,
  `opentelemetry_oban`), then, first thing in `Application.start/2`:

      KetSdk.OTel.setup(key: System.fetch_env!("KET_SECRET_KEY"), host: "https://ket.example.com",
        ecto_repos: [MyApp.Repo])

  It points the OTLP/HTTP trace exporter at Ket's receiver with the `ket_sk_` key, sets the 21 §6.1 resource
  attributes and a parent-based ratio sampler from the env's `tracing.sample` (read once from `GET /f/v1/bootstrap`),
  restarts `:opentelemetry` with that configuration, and sets up the instrumentation libraries that are present.
  `OTEL_*` variables still win (the Erlang SDK reads them over the application environment). The Ket SDK's own
  calls then carry the active span's `traceparent` (`KetSdk.Trace`, 21 §6.5). The Erlang logs bridge is still
  experimental upstream, so logs are not exported here.

  Options: `:key`, `:host` (default `KET_SECRET_KEY` / `KET_KEY` and `KET_HOST`), `:service` (default the key's
  client slug from the env settings, else the OTP app of the caller), `:version`, `:environment`, `:sample` (0..1),
  `:ecto_repos` (event prefixes are derived from the repo modules), `:tracing` (`false` turns it off),
  `:env_settings` (`false` skips the bootstrap read), `:adapter` (the `KetSdk.HTTP` adapter of the bootstrap read).

  Returns `:ok`, `:disabled` (tracing off: `tracing: false`, `OTEL_SDK_DISABLED=true` or the env's
  `enabled: false`) or `{:error, reason}` (`:opentelemetry_not_installed`, `:no_key_or_host`, a start failure).
  """

  alias KetSdk.HTTP

  @spec setup(keyword()) :: :ok | :disabled | {:error, term()}
  def setup(opts \\ []) do
    key = opts[:key] || System.get_env("KET_SECRET_KEY") || System.get_env("KET_KEY")
    host = opts[:host] || System.get_env("KET_HOST")

    cond do
      opts[:tracing] == false or System.get_env("OTEL_SDK_DISABLED") == "true" -> :disabled
      not Code.ensure_loaded?(:opentelemetry_exporter) -> {:error, :opentelemetry_not_installed}
      is_nil(key) or is_nil(host) -> {:error, :no_key_or_host}
      true -> start(String.trim_trailing(host, "/"), key, opts)
    end
  end

  defp start(host, key, opts) do
    settings = if opts[:env_settings] != false, do: env_settings(host, key, opts[:adapter])

    if settings && settings["enabled"] == false do
      :disabled
    else
      configure(host, key, opts, settings || %{})
    end
  end

  @doc "The env's tracing settings from `GET /f/v1/bootstrap` (nil when Ket cannot be reached)."
  @spec env_settings(String.t(), String.t(), module() | {module(), term()} | nil) :: map() | nil
  def env_settings(host, key, adapter \\ nil) do
    req = %{
      method: :get,
      url: host <> "/f/v1/bootstrap",
      headers: [{"authorization", "Bearer " <> key}],
      body: nil,
      timeout: 5_000
    }

    with {:ok, 200, _, body} <- HTTP.request(adapter || HTTP.Httpc, req),
         {:ok, %{"tracing" => %{} = t}} <- KetSdk.JSON.decode(body) do
      t
    else
      _ -> nil
    end
  end

  @doc false
  # the application environment of :opentelemetry and :opentelemetry_exporter (pure, for the tests)
  def config(host, key, opts, settings) do
    sample = opts[:sample] || settings["sample"] || 1.0

    service =
      opts[:service] || settings["service"] || to_string(Application.get_application(__MODULE__))

    resource =
      [
        {"service.name", service},
        {"service.version", opts[:version]},
        {"deployment.environment.name", opts[:environment]},
        {"telemetry.distro.name", "ket_sdk"},
        {"telemetry.distro.version", to_string(Application.spec(:ket_sdk, :vsn) || "")},
        {"ket.source", "sdk:elixir"}
      ]
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
      |> Map.new()

    otel = [
      span_processor: :batch,
      traces_exporter: :otlp,
      resource: resource,
      sampler: {:parent_based, %{root: {:trace_id_ratio_based, sample / 1}}}
    ]

    exporter = [
      otlp_protocol: :http_protobuf,
      otlp_traces_endpoint: host <> "/otlp/v1/traces",
      otlp_headers: [{"authorization", "Bearer " <> key}]
    ]

    {otel, exporter}
  end

  defp configure(host, key, opts, settings) do
    {otel, exporter} = config(host, key, opts, settings)
    for {k, v} <- otel, do: Application.put_env(:opentelemetry, k, v)
    for {k, v} <- exporter, do: Application.put_env(:opentelemetry_exporter, k, v)
    # the SDK reads its configuration when it starts
    _ = Application.stop(:opentelemetry)

    with {:ok, _} <- Application.ensure_all_started(:opentelemetry_exporter),
         {:ok, _} <- Application.ensure_all_started(:opentelemetry) do
      instrument(opts)
    end
  end

  # the instrumentation libraries present; a variable module: they are optional
  defp instrument(opts) do
    call(OpentelemetryBandit, :setup, [])
    call(OpentelemetryPhoenix, :setup, [[adapter: :bandit]])
    call(OpentelemetryFinch, :setup, [])
    call(OpentelemetryOban, :setup, [])

    for repo <- opts[:ecto_repos] || [] do
      prefix =
        repo |> Module.split() |> Enum.map(&Macro.underscore/1) |> Enum.map(&String.to_atom/1)

      call(OpentelemetryEcto, :setup, [prefix])
    end

    :ok
  end

  defp call(mod, fun, args) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)),
      do: apply(mod, fun, args)
  rescue
    _ -> :error
  end
end
