defmodule Ket.AI.Jobs.VideoCallback do
  @moduledoc """
  Delivers one video job callback (04 §24.4, `Ket.AI.Videos.deliver/1`) on queue `ai_async`: the first try plus 5
  retries, 10 s, 1 min, 5 min, 30 min and 2 h after the failures; an address the egress guard refuses is not retried.
  """
  @schedule [10, 60, 300, 1_800, 7_200]

  use Oban.Worker, queue: :ai_async, max_attempts: length(@schedule) + 1

  alias Ket.AI.Videos

  @doc "The retry delays in seconds."
  def schedule, do: @schedule

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Enum.at(@schedule, attempt - 1, List.last(@schedule))

  @impl Oban.Worker
  def timeout(_job), do: 15_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Videos.deliver(args)
end
