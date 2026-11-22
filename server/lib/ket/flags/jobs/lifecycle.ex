defmodule Ket.Flags.Jobs.Lifecycle do
  @moduledoc """
  The flag lifecycle jobs (05 §7.2, OD-49), one worker with a `task` argument:

    * `check` (daily 03:15 UTC): `Ket.Flags.Lifecycle.check/2` for every project holding flags (stored statuses,
      `flag.stale` and `flag.code_refs_removed` webhook events), then `expire_archived`. A project whose check fails
      (ClickHouse down) is logged and skipped; the job fails at the end so Oban retries it.
    * `expire` (hourly at :25): `Ket.Flags.Lifecycle.expire_archived/1`, so an archived flag leaves the payloads
      within the hour its 30 days end.
    * `digest` (Mondays 08:30 UTC): `Ket.Flags.Lifecycle.digest/1`, the weekly `flag.stale_digest` per project.

  One job per task at a time.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete, keys: [:task]]

  require Logger

  alias Ket.Flags.Lifecycle

  @doc "The `Oban.Cron` crontab entries."
  def crons,
    do: [
      {"15 3 * * *", __MODULE__, args: %{"task" => "check"}},
      {"25 * * * *", __MODULE__, args: %{"task" => "expire"}},
      {"30 8 * * 1", __MODULE__, args: %{"task" => "digest"}}
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task" => "check"}}) do
    failed =
      Enum.reject(Lifecycle.projects(), fn project_id ->
        case Lifecycle.check(project_id) do
          {:ok, _} ->
            true

          {:error, e} ->
            Logger.warning("flag lifecycle check of #{project_id} failed: #{e.message}")
            false
        end
      end)

    {:ok, _} = Lifecycle.expire_archived()
    if failed == [], do: :ok, else: {:error, "#{length(failed)} project checks failed"}
  end

  def perform(%Oban.Job{args: %{"task" => "expire"}}) do
    {:ok, ended} = Lifecycle.expire_archived()
    n = ended |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
    if n > 0, do: Logger.info("flag lifecycle: #{n} archived flags left the payloads")
    :ok
  end

  def perform(%Oban.Job{args: %{"task" => "digest"}}) do
    {:ok, _} = Lifecycle.digest()
    :ok
  end
end
