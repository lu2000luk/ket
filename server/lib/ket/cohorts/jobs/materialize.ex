defmodule Ket.Cohorts.Jobs.Materialize do
  @moduledoc """
  Cohort materialization (02 §10.6), queue `cohorts`. Args:

    * `%{}` (the 15-minute cron): queues one env-wide job per env of every project with a live cohort;
    * `%{"env_id"}`: every live cohort of the env, nested ones first (`Ket.Cohorts.materialize_env/2`);
    * `%{"env_id", "cohort_id"}`: one cohort, on save or `cohorts.materialize` (`Ket.Cohorts.materialize/3`).

  Failures are kept on the cohort's state (`last_error`); the next cron run is the retry. A job waiting with the same
  args absorbs a new one; a running one does not, so a save during a run still gets its own run.
  Two `jobs` nodes never run the same cohort in the same env at once: `Ket.Cohorts.materialize/3` holds a
  cluster-wide `:global` lock per (env, cohort), and the later run waits for it (Oban OSS has no global queue limit).
  A one-cohort run bumps the env's `config_version` (cached insights filtered on it recompute).
  """
  use Oban.Worker,
    queue: :cohorts,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id, "cohort_id" => id}}) do
    case Ket.Cohorts.materialize(env_id, id, bump: true) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.code}
    end
  end

  def perform(%Oban.Job{args: %{"env_id" => env_id}}), do: Ket.Cohorts.materialize_env(env_id)

  def perform(%Oban.Job{}), do: Ket.Cohorts.enqueue_all()
end
