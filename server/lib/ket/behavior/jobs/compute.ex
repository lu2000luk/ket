defmodule Ket.Behavior.Jobs.Compute do
  @moduledoc """
  Behavior vector runs (02 §9.6), queue `rollups`. Args:

    * `%{"mode" => "full" | "incremental"}` (the nightly and hourly crons): one job per env of every live space;
    * `%{"env_id", "space_id", "mode", "new_model"}`: one space in one env (`Ket.Behavior.compute/3`), also on
      create, definition change, delete (purges the vectors) and `behavior_spaces.recompute`.

  Failures are kept on the space's state (`last_error`); the next cron run is the retry. A job waiting with the same
  args absorbs a new one. Two `jobs` nodes never run the same space in the same env at once (`:global` lock, taken
  without waiting: a busy incremental is dropped, any other run snoozes 60 s).
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  @doc "The `Oban.Cron` crontab entries: nightly full at 02:23 UTC, hourly incremental at minute 41."
  def cron,
    do: [
      {"23 2 * * *", __MODULE__, args: %{"mode" => "full"}},
      {"41 * * * *", __MODULE__, args: %{"mode" => "incremental"}}
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id, "space_id" => id} = args}) do
    opts = [mode: mode(args["mode"]), new_model: args["new_model"] == true]

    case Ket.Behavior.compute(env_id, id, opts) do
      # an incremental is covered by the next hourly run; a full, delete or recompute waits for the running one
      {:ok, :busy} -> if opts[:mode] == :incremental, do: :ok, else: {:snooze, 60}
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.code}
    end
  end

  def perform(%Oban.Job{args: %{"mode" => mode}}),
    do: Ket.Behavior.enqueue_all(to_string(mode(mode)))

  defp mode("incremental"), do: :incremental
  defp mode(_), do: :full
end
