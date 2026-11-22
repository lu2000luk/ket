defmodule Ket.AI.Satisfaction.Jobs.Sweep do
  @moduledoc """
  Every minute (04 §13.3): closes the windows of messages still provisional `window_ms` (10 min) plus the 10 s
  ingest delay after their response (`ended = 1`), and re-estimates messages with signals received after their
  estimate (`updated`, at most 3 per message), each at most `limit` (2,000) per run, batched per env.
  """
  use Oban.Worker, queue: :ai_async, max_attempts: 1, unique: [period: 50]

  alias Ket.AI.Satisfaction.{Estimator, Store}

  @window_ms 600_000 + 10_000
  @limit 2_000

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _} = run([])
    :ok
  end

  @doc "One sweep (`opts`: `conn`, `database`, `window_ms`, `limit`); `{:ok, %{ended, updated}}`."
  def run(opts) do
    window = Keyword.get(opts, :window_ms, @window_ms)
    limit = Keyword.get(opts, :limit, @limit)

    with {:ok, due} <- Store.due(window, limit, opts),
         {:ok, late} <- Store.late(3, limit, opts) do
      {:ok,
       %{
         ended: batch(due, %{"ended" => true}, opts),
         updated: batch(late, %{}, opts)
       }}
    end
  end

  defp batch(pairs, extra, opts) do
    pairs
    |> Enum.group_by(&elem(&1, 0), &Map.put(extra, "id", elem(&1, 1)))
    |> Enum.reduce(0, fn {env_id, items}, n ->
      case env_id && Estimator.estimate(env_id, items, opts) do
        {:ok, k} -> n + k
        _ -> n
      end
    end)
  end
end
