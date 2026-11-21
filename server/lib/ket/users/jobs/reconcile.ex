defmodule Ket.Users.Jobs.Reconcile do
  @moduledoc """
  Identity reconcile backstop (02 §8.3 step 3): every 5 minutes, `Ket.Users.Identity.replay/3` for every env with
  identity events received in the 5-minute slice that ended 5 minutes before the run (time for the batcher to land
  them in ClickHouse). Each slice is replayed once; replay is idempotent, so a retried run only re-checks.
  shortcut: the slice of a run that never fires (no `jobs` node at that minute) is not replayed; add a checkpoint
  row if outages longer than 5 minutes need it.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 240]

  alias Ket.Users.Identity

  @slice_ms 300_000

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{scheduled_at: at}), do: run(DateTime.to_unix(at, :millisecond))

  @doc "Replays the slice `[at_ms - 10 min, at_ms - 5 min)`."
  def run(at_ms) do
    {since, until} = {at_ms - 2 * @slice_ms, at_ms - @slice_ms}

    with {:ok, envs} <- Identity.identity_envs(since, until),
         do: Enum.reduce_while(envs, :ok, &replay(&1, since, until, &2))
  end

  defp replay(env, since, until, :ok) do
    case Identity.replay(env, since, until) do
      {:ok, _} -> {:cont, :ok}
      {:error, _} = error -> {:halt, error}
    end
  end
end
