defmodule Ket.Jobs.PruneTest do
  # Oban retention (01 §7.5): finished jobs after 7 days, dead letters after 30.
  use Ket.RepoCase, async: false

  alias Ket.Jobs.Prune
  alias Oban.Job

  defp job(state, field, days_ago) do
    at = DateTime.add(DateTime.utc_now(), -days_ago * 86_400)

    Repo.insert!(
      struct!(%Job{worker: "W", queue: "default", args: %{}, state: state}, [{field, at}])
    )
  end

  test "deletes completed and cancelled after 7 days, discarded after 30, nothing live" do
    gone = [
      job("completed", :completed_at, 8),
      job("cancelled", :cancelled_at, 8),
      job("discarded", :discarded_at, 31)
    ]

    kept = [
      job("completed", :completed_at, 6),
      job("discarded", :discarded_at, 20),
      job("available", :scheduled_at, 60)
    ]

    assert Prune.run(DateTime.utc_now()) == 3
    for j <- gone, do: assert(Repo.get(Job, j.id) == nil)
    for j <- kept, do: assert(Repo.get(Job, j.id))
    assert Prune.cron() == {"11 * * * *", Prune}
  end
end
