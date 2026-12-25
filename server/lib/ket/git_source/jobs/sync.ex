defmodule Ket.GitSource.Jobs.Sync do
  @moduledoc """
  One sync of a forge-primary project (`Ket.GitSource.Follow.sync/2`, 14 §7.2), queue `git_source`: unique per project
  while it waits, so a burst of pushes is one sync; one that starts while another runs snoozes until it is done.
  Failures are on the source and the poll retries, so the job itself does not.
  """
  use Oban.Worker,
    queue: :git_source,
    max_attempts: 1,
    unique: [keys: [:project_id], period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Ket.GitSource
  alias Ket.GitSource.Follow

  @doc "Queues a sync of `project_id`; `trigger` is `webhook`, `poll`, `manual` or `updated`."
  @spec enqueue(String.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(project_id, trigger),
    do: %{project_id: project_id, trigger: trigger} |> new() |> Oban.insert()

  # the download and its indexing may each take `fetch_timeout_s`, builds and deploys come on top
  @impl true
  def timeout(%Oban.Job{args: %{"project_id" => id}}) do
    fetch = if s = GitSource.active(id), do: s.fetch_timeout_s, else: 0
    :timer.minutes(15) + 2 * :timer.seconds(fetch)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id} = args}) do
    case Follow.sync(id, args["trigger"] || "poll") do
      {:ok, %{status: "busy"}} -> {:snooze, 10}
      {:ok, _} -> :ok
    end
  end
end

defmodule Ket.GitSource.Jobs.Poll do
  @moduledoc """
  Every minute: a `Ket.GitSource.Jobs.Sync` for every forge-primary project whose `poll_seconds` have passed since its
  last sync, and a `Ket.GitSource.Jobs.PullRequests` for those whose `pr_poll_seconds` have, so missed or missing
  webhooks converge (14 §4.4); a migration whose node died is ended (`Ket.GitSource.Migration.reap/1`). Queue
  `git_source`.
  """
  use Oban.Worker, queue: :git_source, max_attempts: 1, unique: [period: 50]

  alias Ket.GitSource
  alias Ket.GitSource.Jobs.Sync
  alias Ket.GitSource.Migration

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()
    Migration.reap(now)
    for s <- GitSource.due(now), do: {:ok, _} = Sync.enqueue(s.project_id, "poll")
    for s <- GitSource.due_pulls(now), do: GitSource.refresh_pulls(s.project_id, nil)
    :ok
  end
end

defmodule Ket.GitSource.Jobs.WriteBack do
  @moduledoc """
  The commit of a change that took effect in Ket first (14 §7.3): a rollback, a canary's end, an approved request, a
  deleted or renamed script. `Ket.GitSource.write_back/2` for `%{"write" => gfw id}`, queue `git_source`: retried for
  about a day while the forge is unreachable, given up at once when it refuses.
  """
  use Oban.Worker, queue: :git_source, max_attempts: 16

  alias Ket.GitSource

  # it follows the branch first, which may download
  @impl true
  def timeout(%Oban.Job{args: %{"write" => id}}) do
    fetch = if s = GitSource.source_of(id), do: s.fetch_timeout_s, else: 0
    :timer.minutes(10) + 2 * :timer.seconds(fetch)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"write" => id}, attempt: n, max_attempts: max}),
    do: GitSource.write_back(id, n >= max)
end

defmodule Ket.GitSource.Jobs.PullRequests do
  @moduledoc """
  A look at a forge-primary project's pull requests (`Ket.GitSource.PullRequests.sync/3`, 14 §7.5), all open ones or
  `number`: queue `git_source`, unique while it waits. Failures are on the source (`pulls_error`) and the poll retries.
  """
  use Oban.Worker,
    queue: :git_source,
    max_attempts: 1,
    unique: [
      keys: [:project_id, :number],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.GitSource
  alias Ket.GitSource.PullRequests

  # heads are downloaded and built, a merge is followed
  @impl true
  def timeout(%Oban.Job{args: %{"project_id" => id}}) do
    fetch = if s = GitSource.active(id), do: s.fetch_timeout_s, else: 0
    :timer.minutes(15) + 3 * :timer.seconds(fetch)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id} = args}) do
    case PullRequests.sync(id, args["number"], "poll") do
      {:ok, %{status: "busy"}} -> {:snooze, 10}
      {:ok, _} -> :ok
    end
  end
end

defmodule Ket.GitSource.Jobs.Report do
  @moduledoc """
  One report to the forge (`Ket.GitSource.Checks.report/1`, 14 §7.5), queue `git_source`: unique while it waits, waits
  for running builds, tried again a few times when the forge does not take it.
  """
  use Oban.Worker,
    queue: :git_source,
    max_attempts: 4,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  alias Ket.GitSource
  alias Ket.GitSource.Checks

  @impl true
  def timeout(%Oban.Job{args: %{"project_id" => id}}) do
    tests = if s = GitSource.active(id), do: s.test_timeout_s, else: 0
    :timer.minutes(10) + :timer.seconds(tests)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}), do: Checks.report(args)
end

defmodule Ket.GitSource.Jobs.Migrate do
  @moduledoc """
  One move of a project between Ket's repository and a forge (`Ket.GitSource.Migration.run/1`, 14 §7.6), queue
  `git_source`. Never retried by itself: how it ended is on the migration, and starting again goes on where it stopped.
  """
  use Oban.Worker, queue: :git_source, max_attempts: 1

  alias Ket.GitSource.Migration

  # each request has a timeout of its own; this only ends a run that hangs between them
  @impl true
  def timeout(_job), do: :timer.hours(2)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"migration" => id}}), do: Migration.run(id)
end
