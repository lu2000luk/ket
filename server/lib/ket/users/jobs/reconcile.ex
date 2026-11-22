defmodule Ket.Users.Jobs.Reconcile do
  @moduledoc """
  Identity reconcile backstop (02 §8.3 step 3): every 5 minutes, `Ket.Users.Identity.replay/3` for every env with
  identity events received in the slice from the previous completed run's end (the watermark, read from that run's
  Oban job) to the 5-minute boundary 5 minutes before this run (time for the batcher to land events in ClickHouse).
  Slices tile with no gap: one bounded by job `inserted_at` (stable over retries) floored to 5 minutes, and a run that
  never fired or failed is covered by the next completed one. Replay is idempotent, so an overlap only re-checks.
  shortcut: catch-up after an outage is capped at 6 h (and needs the completed job, kept 7 d by the Pruner); a longer
  outage needs `run/2` by hand for the rest.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 240]

  import Ecto.Query, only: [from: 2]

  alias Ket.Users.Identity

  @slice_ms 300_000
  @max_catch_up_ms 6 * 3_600_000

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{id: id, inserted_at: at}) do
    prev =
      Ket.Repo.one(
        from j in Oban.Job,
          where: j.worker == ^inspect(__MODULE__) and j.state == "completed" and j.id != ^id,
          select: max(j.inserted_at)
      )

    {since, until} = slice(ms(at), prev && ms(prev))
    run(since, until)
  end

  @doc "The slice `[since, until)` of a run at `at_ms` whose previous completed run was at `prev_ms` (or nil)."
  def slice(at_ms, prev_ms) do
    until = edge(at_ms)
    since = if prev_ms, do: max(edge(prev_ms), until - @max_catch_up_ms), else: until - @slice_ms
    {since, until}
  end

  @doc """
  Replays the identity events received in `[since_ms, until_ms)`, one 5-minute slice at a time (`slices/2`), so a
  catch-up after an outage loads and re-merges one slice's events per replay, not hours of them.
  """
  def run(since_ms, until_ms) do
    Enum.reduce_while(slices(since_ms, until_ms), :ok, fn {s, u}, :ok ->
      with {:ok, envs} <- Identity.identity_envs(s, u),
           :ok <- Enum.reduce_while(envs, :ok, &replay(&1, s, u, &2)) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc "`[since_ms, until_ms)` cut into consecutive slices of at most 5 minutes."
  def slices(since_ms, until_ms) when since_ms >= until_ms, do: []

  def slices(since_ms, until_ms),
    do: [{since_ms, min(since_ms + @slice_ms, until_ms)} | slices(since_ms + @slice_ms, until_ms)]

  defp replay(env, since, until, :ok) do
    case Identity.replay(env, since, until) do
      {:ok, _} -> {:cont, :ok}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp edge(at_ms), do: at_ms - rem(at_ms, @slice_ms) - @slice_ms
  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)
  defp ms(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> ms()
end
