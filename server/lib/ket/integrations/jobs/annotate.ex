defmodule Ket.Integrations.Jobs.Annotate do
  @moduledoc """
  One annotation push to one `annotation_sink` install (12 §7.4, 22 §21), inserted by `Ket.Integrations.Annotations`
  (`push/1` does the work): a row (`ann`, one waiting job per row and install), the deletion of its Grafana id
  (`delete`) or a one-off `annotation`. A failure retries with backoff, 8 attempts; the change that caused it never
  waits for it.
  """
  use Oban.Worker, queue: :integrations, max_attempts: 8

  alias Ket.Integrations.Annotations

  @doc "Queues the push of a row (`args` `int`, `ann`, `env`, optional `delete`), unless one already waits."
  @spec row(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def row(args) do
    args
    |> new(
      unique: [keys: [:int, :ann, :delete], period: :infinity, states: [:available, :scheduled]]
    )
    |> Oban.insert()
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(trunc(:math.pow(2, n) * 5), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Annotations.push(args)
end
