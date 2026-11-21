defmodule Ket.HealthJobsTest do
  # the named Oban instance is node-global
  use Ket.RepoCase, async: false

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ok
  end

  defp insert(queue, age_s) do
    {:ok, job} = Oban.insert(Oban.Job.new(%{}, worker: "Ket.HealthJobsTest.Noop", queue: queue))
    at = DateTime.add(DateTime.utc_now(), -age_s)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [scheduled_at: at])
  end

  test "jobs is down while a job waits in available past the lag, exports excepted" do
    assert :ok = Ket.Health.jobs(1_800)

    insert(:default, 60)
    insert(:exports, 7_200)
    assert :ok = Ket.Health.jobs(1_800)

    insert(:default, 7_200)
    assert {:error, %{late_jobs: 1}} = Ket.Health.jobs(1_800)
  end
end
