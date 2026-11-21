defmodule Ket.ObanTest do
  @moduledoc "Spike S1 (docs/spikes/S1.md): the Oban behaviours Ket relies on, through the real engine on whichever adapter is under test."
  use Ket.RepoCase

  alias Oban.Job

  @moduletag capture_log: true

  defmodule Worker do
    use Oban.Worker, max_attempts: 3, unique: [period: 60, fields: [:worker, :args]]

    @impl true
    def backoff(_job), do: 1

    @impl true
    def perform(%Job{args: args, attempt: attempt}) do
      send(:s1_test, {:ran, args, attempt})
      if args["fail_until"] && attempt < args["fail_until"], do: {:error, :boom}, else: :ok
    end
  end

  defmodule Slow do
    use Oban.Worker, queue: :slow

    @impl true
    def perform(_job) do
      n = Agent.get_and_update(:s1_count, &{&1 + 1, &1 + 1})
      Agent.update(:s1_max, &max(&1, n))
      Process.sleep(200)
      Agent.update(:s1_count, &(&1 - 1))
    end
  end

  setup do
    Process.register(self(), :s1_test)
    :ok
  end

  defp start_oban(opts) do
    repo = Ket.Repo.impl()
    engine = if Ket.Repo.dialect() == :postgres, do: Oban.Engines.Basic, else: Oban.Engines.Lite

    start_supervised!(
      {Oban,
       [
         repo: repo,
         engine: engine,
         notifier: Oban.Notifiers.PG,
         peer: Oban.Peers.Global,
         stage_interval: 100,
         queues: [default: 5]
       ]
       |> Keyword.merge(opts)}
    )
  end

  defp state(id), do: Ket.Repo.get!(Job, id).state

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(100) && wait_until(fun, tries - 1)
    end
  end

  defp wait_state(id, state), do: wait_state(id, state, 50)

  defp wait_state(id, state, tries) do
    cond do
      state(id) == state -> :ok
      tries == 0 -> flunk("job #{id} is #{state(id)}, wanted #{state}")
      true -> Process.sleep(100) && wait_state(id, state, tries - 1)
    end
  end

  test "insert runs the job through the engine" do
    start_oban([])
    {:ok, job} = Oban.insert(Worker.new(%{"n" => 1}))
    assert_receive {:ran, %{"n" => 1}, 1}, 5_000
    wait_state(job.id, "completed")
  end

  test "unique jobs are not inserted twice" do
    start_oban(queues: [])
    {:ok, a} = Oban.insert(Worker.new(%{"n" => 2}))
    {:ok, b} = Oban.insert(Worker.new(%{"n" => 2}))
    assert b.conflict?
    assert a.id == b.id
    assert Ket.Repo.aggregate(Job, :count) == 1
  end

  test "scheduled jobs wait for their time" do
    start_oban([])
    {:ok, job} = Oban.insert(Worker.new(%{"n" => 3}, schedule_in: 2))
    assert job.state == "scheduled"
    refute_receive {:ran, _, _}, 1_000
    assert_receive {:ran, %{"n" => 3}, 1}, 5_000
    wait_state(job.id, "completed")
  end

  test "failed jobs retry with backoff" do
    start_oban([])
    {:ok, job} = Oban.insert(Worker.new(%{"n" => 4, "fail_until" => 2}))
    assert_receive {:ran, _, 1}, 5_000
    assert_receive {:ran, _, 2}, 5_000
    wait_state(job.id, "completed")
    assert [%{"error" => _}] = Ket.Repo.get!(Job, job.id).errors
  end

  # Oban.Plugins.Cron is deprecated in 2.24 for Oban.Cron; the first evaluation waits for the next minute
  @tag timeout: 90_000
  test "cron enqueues and runs" do
    start_oban(plugins: [{Oban.Cron, crontab: [{"* * * * *", Worker, args: %{"n" => 5}}]}])
    assert_receive {:ran, %{"n" => 5}, 1}, 75_000
  end

  test "pruner deletes old completed jobs and keeps recent ones" do
    start_oban(queues: [], plugins: [{Oban.Plugins.Pruner, max_age: 60, interval: 100}])
    {:ok, old} = Oban.insert(Worker.new(%{"n" => 6}))
    {:ok, fresh} = Oban.insert(Worker.new(%{"n" => 7}))
    now = DateTime.utc_now()

    # Basic prunes completed jobs by scheduled_at, Lite by completed_at: age both
    for {job, ago} <- [{old, 3_600}, {fresh, 0}] do
      at = DateTime.add(now, -ago)

      Job
      |> where(id: ^job.id)
      |> Ket.Repo.update_all(set: [state: "completed", completed_at: at, scheduled_at: at])
    end

    wait_until(fn -> Ket.Repo.aggregate(Job, :count) == 1 end)
    assert [fresh_id] = Ket.Repo.all(from j in Job, select: j.id)
    assert fresh_id == fresh.id
  end

  test "lifeline rescues an orphaned executing job, which then runs" do
    start_oban(plugins: [{Oban.Plugins.Lifeline, rescue_after: 1_000, interval: 200}])
    {:ok, job} = Oban.insert(Worker.new(%{"n" => 8}, schedule_in: 3_600))
    long_ago = DateTime.add(DateTime.utc_now(), -60)

    # what a crashed node leaves behind
    Job
    |> where(id: ^job.id)
    |> Ket.Repo.update_all(
      set: [
        state: "executing",
        attempt: 1,
        attempted_at: long_ago,
        scheduled_at: long_ago,
        attempted_by: ["dead@node", "dead-uuid"]
      ]
    )

    assert_receive {:ran, %{"n" => 8}, 2}, 10_000
    wait_state(job.id, "completed")
  end

  test "queues run jobs concurrently up to their limit" do
    start_supervised!(%{
      id: :s1_count,
      start: {Agent, :start_link, [fn -> 0 end, [name: :s1_count]]}
    })

    start_supervised!(%{id: :s1_max, start: {Agent, :start_link, [fn -> 0 end, [name: :s1_max]]}})
    start_oban(queues: [slow: 4])
    ids = for _ <- 1..12, do: elem(Oban.insert(Slow.new(%{})), 1).id
    for id <- ids, do: wait_state(id, "completed", 100)
    assert Agent.get(:s1_max, & &1) in 2..4
  end
end
