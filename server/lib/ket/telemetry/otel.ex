defmodule Ket.Telemetry.Otel do
  @moduledoc """
  Ket's own traces (08 §8.2): the OpenTelemetry SDK config built from the boot config (`config/runtime.exs`) and the
  instrumentation attached at start (Bandit, Ecto, Oban).

  Off unless `KET_TELEMETRY_OTLP_ENDPOINT` is set: then spans go through the batch processor to that OTLP/HTTP base
  URL (`/v1/traces` is appended); the standard `OTEL_EXPORTER_OTLP_HEADERS`, `_COMPRESSION` and `OTEL_SERVICE_NAME`
  vars apply on top. Sampling is parent-based; roots go through `Ket.Telemetry.Otel.Sampler`. Per-env export of
  customer-facing data is the `otlp` integration (12 §6.3, `Ket.Otel.Export`), not this module.
  """

  alias Ket.Telemetry.Otel.Sampler

  @doc "`{opentelemetry app env, opentelemetry_exporter app env}` for the boot config."
  @spec config(keyword()) :: {keyword(), keyword()}
  def config(boot) do
    case boot[:telemetry_otlp_endpoint] do
      nil ->
        {[traces_exporter: :none], []}

      url ->
        {[
           traces_exporter: :otlp,
           span_processor: :batch,
           sampler: sampler(boot),
           resource: %{service: %{name: "ket"}}
         ], [otlp_protocol: :http_protobuf, otlp_endpoint: url]}
    end
  end

  @doc "The SDK sampler spec: parent-based, roots by `Ket.Telemetry.Otel.Sampler`."
  def sampler(boot) do
    {:parent_based,
     %{
       root:
         {Sampler,
          %{
            ratio: Keyword.get(boot, :telemetry_sample_ratio, 0.01),
            ai_ratio: Keyword.get(boot, :telemetry_ai_sample_ratio, 0.001)
          }}
     }}
  end

  @doc "Whether this node exports its own traces."
  def enabled?(boot \\ Application.get_env(:ket, :boot, [])),
    do: is_binary(boot[:telemetry_otlp_endpoint])

  @doc """
  Attaches the Bandit (server spans), Ecto (query spans under a sampled parent) and Oban (job spans) instrumentation
  when tracing is on. Idempotent: an attached handler is left as it is.
  """
  @spec setup(keyword()) :: :ok
  def setup(boot \\ Application.get_env(:ket, :boot, [])) do
    if enabled?(boot) do
      attach(fn -> OpentelemetryBandit.setup() end)
      attach(fn -> OpentelemetryOban.setup() end)
      for repo <- [:pg, :lite], do: attach(fn -> OpentelemetryEcto.setup([:ket, :repo, repo]) end)
    end

    :ok
  end

  # :telemetry.attach answers {:error, :already_exists} on a second call; the library helpers return it or :ok
  defp attach(fun) do
    fun.()
    :ok
  rescue
    _ -> :ok
  end

  @doc "What the `admin.telemetry` Op shows: export on/off, the endpoint with credentials redacted, the ratios."
  def info(boot \\ Application.get_env(:ket, :boot, [])) do
    endpoint = boot[:telemetry_otlp_endpoint]

    %{
      enabled: is_binary(endpoint),
      endpoint: endpoint && Ket.Config.redact_url(endpoint),
      sample_ratio: Keyword.get(boot, :telemetry_sample_ratio, 0.01),
      ai_sample_ratio: Keyword.get(boot, :telemetry_ai_sample_ratio, 0.001)
    }
  end
end
