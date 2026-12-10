defmodule KetSdk.Trace do
  @moduledoc """
  Ket's own SDK calls join the caller's trace (plan 21 §6.5): the synchronous calls (remote flag evaluation, the
  flags bootstrap) carry the W3C `traceparent` and `tracestate` of the calling process's active span. With
  OpenTelemetry loaded (`:otel_propagator_text_map`) that is automatic; another tracer registers its own
  `set_injector/1`. Batched event flushes never carry one.
  """

  @key {__MODULE__, :injector}

  @doc "Registers `fun.()` → `[{header, value}]` (nil: back to OpenTelemetry when loaded)."
  @spec set_injector((-> [{String.t(), String.t()}]) | nil) :: :ok
  def set_injector(nil) do
    :persistent_term.erase(@key)
    :ok
  end

  def set_injector(fun) when is_function(fun, 0), do: :persistent_term.put(@key, fun)

  @doc "The trace headers for a Ket call made now from this process (`[]` without a span or a tracer)."
  @spec headers() :: [{String.t(), String.t()}]
  def headers do
    fun = :persistent_term.get(@key, nil) || otel()

    case fun && fun.() do
      l when is_list(l) -> for {k, v} <- l, do: {to_string(k), to_string(v)}
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # a variable module: OpenTelemetry is an optional dependency; whether it is on the code path is looked up once
  defp otel do
    mod = :otel_propagator_text_map

    on? =
      case :persistent_term.get({__MODULE__, :otel}, nil) do
        nil ->
          b = Code.ensure_loaded?(mod) and function_exported?(mod, :inject, 1)
          :persistent_term.put({__MODULE__, :otel}, b)
          b

        b ->
          b
      end

    if on?, do: fn -> apply(mod, :inject, [[]]) end
  end
end
