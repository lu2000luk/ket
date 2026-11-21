defmodule Ket.Scripts.Dispatch.Observe do
  @moduledoc """
  One record per handler invocation (03 §6.3 step 6), as the telemetry event `[:ket, :scripts, :dispatch]` with
  measurement `duration_us` and metadata `env_id, hook, variant, status, script, deployment_id, trigger_id, runtime` (`:js` or `:elixir`).
  `status` is a `script_invocations.status` value (03 §14.1): `ok`, `error`, `timeout`, `rejected`, `shed`,
  `circuit_open`, `killed`, `filtered`, `effect_rejected`. Never blocks: no I/O here. The ClickHouse
  `script_invocations` batcher (03 §14.1) is a later issue (#57) and attaches to this event.
  """

  @spec record(map()) :: :ok
  def record(%{duration_us: us} = inv),
    do:
      :telemetry.execute(
        [:ket, :scripts, :dispatch],
        %{duration_us: us},
        Map.delete(inv, :duration_us)
      )
end
