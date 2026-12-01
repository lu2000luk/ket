defmodule Ket.Test.AIRecorded do
  @moduledoc """
  AI request accounting in tests: `attach/0` forwards `[:ket, :ai, :request]` and `Ket.AI.Observe.record/1`'s
  `[:ket, :ai, :observe, :recorded]` to the test process; `recorded_once/2` asserts a request was recorded exactly
  once (one row, one spend count); `env_requests/1` is the env's spend counter of the day.
  """
  use Boundary, check: [in: false, out: false]

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ket.AI.Spend

  def attach do
    handler = "ai-recorded-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:ket, :ai, :request], [:ket, :ai, :observe, :recorded]],
      &__MODULE__.forward/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def forward([:ket, :ai, :request], _m, meta, pid),
    do: send(pid, {:ai_request, meta.request_id, meta})

  def forward(_recorded, _m, meta, pid), do: send(pid, {:ai_recorded, meta.request_id, meta})

  @doc "The next request event of `purpose` (nil: a client request), recorded exactly once; its metadata."
  def recorded_once(purpose, timeout \\ 5_000) do
    assert_receive {:ai_request, id, %{purpose: ^purpose} = meta}, timeout
    assert_receive {:ai_recorded, ^id, %{env_id: env_id}}, timeout
    assert env_id == meta.env_id
    refute_receive {:ai_recorded, ^id, _}, 50
    meta
  end

  @doc """
  Every request event already received, each recorded exactly once and nothing else recorded (for synchronous
  callers); their metadata.
  """
  def recorded_all do
    metas = drain(:ai_request)
    recorded = drain(:ai_recorded)

    assert Enum.sort(Enum.map(recorded, & &1.request_id)) ==
             Enum.sort(Enum.map(metas, & &1.request_id))

    metas
  end

  defp drain(tag) do
    receive do
      {^tag, _id, meta} -> [meta | drain(tag)]
    after
      0 -> []
    end
  end

  def env_requests(env_id), do: Spend.current(env_id, :env, nil).day.requests
end
