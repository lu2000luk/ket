defmodule Ket.Telemetry.Otel.Sampler do
  @moduledoc """
  Root sampler of Ket's own traces (08 §8.2, an `:otel_sampler`): a server span is sampled by its `url.path`: the
  admin port's probes and scrapes and the edge paths (ingest `/i/`, flags `/f/` and `/ofrep/`, computed `/c/`, OTLP
  `/otlp/`, Logpush `/logpush/`, UI files `/u/`) never (ingest and flag eval are not traced per request), `/ai/` at `ai_ratio`,
  everything else at `ratio`; a root job span (Oban, kind consumer) at `ratio`; any other root (a query outside a
  request) never. Children follow their parent (`parent_based`). Errors are kept by the collector's tail rule
  (docs/hosting/operations.md), which head sampling cannot know about.
  """
  @behaviour :otel_sampler

  @never ~w(i f c ofrep otlp logpush u metrics _health _admin)

  @impl true
  def setup(%{ratio: ratio, ai_ratio: ai}) do
    %{
      ratio: :otel_sampler.new({:trace_id_ratio_based, ratio / 1}),
      ai: :otel_sampler.new({:trace_id_ratio_based, ai / 1}),
      off: :otel_sampler.new(:always_off)
    }
  end

  @impl true
  def description(_config), do: "KetRootSampler"

  @impl true
  def should_sample(ctx, trace_id, links, name, kind, attrs, config) do
    sampler = Map.fetch!(config, pick(kind, path(attrs)))
    :otel_sampler.should_sample(sampler, ctx, trace_id, links, name, kind, attrs)
  end

  @doc false
  # :ratio | :ai | :off for a root span's kind and request path (nil: not an HTTP span)
  def pick(_kind, "/" <> path) do
    case String.split(path, "/", parts: 2) do
      ["ai" | _] -> :ai
      [top | _] when top in @never -> :off
      _ -> :ratio
    end
  end

  def pick(:consumer, nil), do: :ratio
  def pick(_kind, _path), do: :off

  defp path(attrs) when is_map(attrs),
    do: Map.get(attrs, :"url.path") || Map.get(attrs, "url.path")

  defp path(_), do: nil
end
